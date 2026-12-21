package gateway

import (
	"context"
	"crypto/sha256"
	"errors"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/storage"
)

func subscribeForTest(t *testing.T, c *client, server *httptest.Server, query string) *websocket.Conn {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	socket, _, err := websocket.Dial(ctx, "wss"+strings.TrimPrefix(server.URL, "https")+"/v1/events?"+query,
		&websocket.DialOptions{HTTPClient: server.Client(), HTTPHeader: http.Header{"Authorization": {"Bearer " + c.token}}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { socket.CloseNow() })
	return socket
}

type stopWatcher struct {
	started, stopped chan struct{}
	late             chan error
}

func (m stopWatcher) Generate(ctx context.Context, _ harness.Input, emit func(string) error) (harness.Response, error) {
	close(m.started)
	<-ctx.Done()
	close(m.stopped)
	m.late <- emit("late")
	return harness.Response{}, ctx.Err()
}

func TestInterruptSignalWhileDatabaseBusy(t *testing.T) {
	checkBusyInterrupt(t, false)
}

func TestInterruptSignalWhileChangingResultSubscriptionUnderLoad(t *testing.T) {
	checkBusyInterrupt(t, true)
}

func checkBusyInterrupt(t *testing.T, withResults bool) {
	db, err := storage.Open(filepath.Join(t.TempDir(), "hold.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	watcher := stopWatcher{make(chan struct{}), make(chan struct{}), make(chan error, 1)}
	rt := harness.NewLive(db, watcher, []string{"trial"})
	t.Cleanup(rt.Close)
	api, code := New(t.Context(), db, rt)
	if withResults {
		// Let the writer wait on the same database while the control reader
		// handles repeated opt-in changes. No synthetic completion is sent.
		api.watchResults = func(string) (<-chan struct{}, func()) { return make(chan struct{}), func() {} }
	}
	server := httptest.NewTLSServer(api)
	t.Cleanup(server.Close)
	c := &client{t: t, api: api}
	c.pair(code)
	var info struct {
		Assistant struct {
			Supported bool `json:"stop_signal"`
		}
	}
	c.call("GET", "/v1/info", nil, 200, &info)
	if !info.Assistant.Supported {
		t.Fatal("missing capability")
	}
	socket := subscribeForTest(t, c, server, "interrupt=1")
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	var record storage.Record
	c.call("POST", "/v1/chats", storage.Command{ModelID: "trial", RequestID: "busy", Prompt: "wait"}, 202, &record)
	var initial storage.Event
	if err := wsjson.Read(ctx, socket, &initial); err != nil || initial.Payload.ChatID != record.ID {
		t.Fatal("start event", err)
	}
	select {
	case <-watcher.started:
	case <-ctx.Done():
		t.Fatal("did not start")
	}
	conn, err := db.DB.Conn(ctx)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	if withResults {
		for range 10 {
			for _, control := range []string{"research on", "research off"} {
				if err := socket.Write(ctx, websocket.MessageText, []byte(control)); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	if err := socket.Write(ctx, websocket.MessageText, []byte("stop busy")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-watcher.stopped:
	case <-ctx.Done():
		t.Fatal("waiting for the writer blocked cancellation")
	}
	if err := conn.Close(); err != nil {
		t.Fatal(err)
	}
	select {
	case err := <-watcher.late:
		if !errors.Is(err, context.Canceled) {
			t.Fatal("accepted late text", err)
		}
	case <-ctx.Done():
		t.Fatal("late callback never returned")
	}
	var final storage.Event
	if err := wsjson.Read(ctx, socket, &final); err != nil || final.Payload.Status != "cancelled" || final.Seq != initial.Seq+1 {
		t.Fatal("signal must publish only the normal terminal event", err)
	}
	var ack struct {
		Accepted bool
		Chat     storage.Record
	}
	c.call("POST", "/v2/chat-stops", map[string]string{"request_id": "busy"}, 200, &ack)
	if !ack.Accepted || ack.Chat.ID != record.ID || ack.Chat.Version != final.Payload.Version || ack.Chat.Output != "" || ack.Chat.Status != "cancelled" {
		t.Fatal("missing durable confirmation or late output")
	}
}

func TestInterruptSignalIsDeviceAndRequestScoped(t *testing.T) {
	c, code, closeService := service(t, filepath.Join(t.TempDir(), "isolation.sqlite"))
	t.Cleanup(closeService)
	c.pair(code)
	second := &client{t: t, api: c.api, token: storage.ID()}
	digest := sha256.Sum256([]byte(second.token))
	if _, err := c.api.db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('other','test',?)", digest[:]); err != nil {
		t.Fatal(err)
	}
	server := httptest.NewTLSServer(c.api)
	t.Cleanup(server.Close)
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	socket := subscribeForTest(t, second, server, "interrupt=1")
	var a, b storage.Record
	cmd := storage.Command{RequestID: "shared", Prompt: "hold"}
	c.call("POST", "/v1/chats", cmd, 202, &a)
	second.call("POST", "/v1/chats", cmd, 202, &b)
	for _, request := range []string{"future", "shared", "shared"} {
		if err := socket.Write(ctx, websocket.MessageText, []byte("stop "+request)); err != nil {
			t.Fatal(err)
		}
	}
	for {
		var e storage.Event
		if err := wsjson.Read(ctx, socket, &e); err != nil || e.Payload.ChatID != b.ID {
			t.Fatal("wrong event", err)
		}
		if e.Payload.Status == "cancelled" {
			break
		}
	}
	c.call("GET", "/v1/chats/"+a.ID, nil, 200, &a)
	if a.Status != "running" {
		t.Fatal("other device stopped")
	}
	second.call("POST", "/v1/chats", storage.Command{RequestID: "future", Prompt: "hold"}, 202, &b)
	if b.Status != "running" {
		t.Fatal("signal created a marker for a future request")
	}
	second.call("POST", "/v2/device/revoke", map[string]bool{"confirm": true}, 200, nil)
	for {
		_, _, err := socket.Read(ctx)
		if err != nil {
			if ctx.Err() != nil {
				t.Fatal("socket not closed on revoke")
			}
			break
		}
	}
	second.call("POST", "/v2/chat-stops", map[string]string{"request_id": "future"}, 401, nil)
	c.call("POST", "/v1/chats/"+a.ID+"/cancel", nil, 200, &a)
}

func TestInterruptSignalRejectsInvalidFramesAndHasSeparateLimit(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "syntax.sqlite"))
	t.Cleanup(stop)
	c.pair(code)
	server := httptest.NewTLSServer(c.api)
	t.Cleanup(server.Close)
	var rec storage.Record
	c.call("POST", "/v1/chats", storage.Command{RequestID: "valid", Prompt: "hold"}, 202, &rec)
	ctx, cancel := context.WithTimeout(t.Context(), 6*time.Second)
	defer cancel()
	closed := func(sock *websocket.Conn) {
		t.Helper()
		if _, _, err := sock.Read(ctx); err == nil || ctx.Err() != nil {
			t.Fatal("expected a closed stream", err)
		}
	}
	for _, tc := range []struct {
		query string
		kind  websocket.MessageType
		text  string
	}{
		{"", websocket.MessageText, "stop valid"},
		{"&interrupt=1&interrupt=1", websocket.MessageText, "stop valid"},
		{"&interrupt=1", websocket.MessageText, "STOP valid"},
		{"&interrupt=1", websocket.MessageBinary, "stop valid"},
		{"&interrupt=1", websocket.MessageText, "stop valid\n"},
		{"&interrupt=1", websocket.MessageText, "stop " + strings.Repeat("z", 101)},
	} {
		socket := subscribeForTest(t, c, server, "after=999999"+tc.query)
		if err := socket.Write(ctx, tc.kind, []byte(tc.text)); err != nil {
			t.Fatal(err)
		}
		closed(socket)
	}
	c.api.limits.Lock()
	c.api.counts["signal:"+rec.Device] = 119
	c.api.limits.Unlock()
	socket := subscribeForTest(t, c, server, "after=999999&interrupt=1")
	for _, id := range []string{strings.Repeat("a", 100), "valid"} {
		if err := socket.Write(ctx, websocket.MessageText, []byte("stop "+id)); err != nil {
			t.Fatal(err)
		}
	}
	closed(socket)
	c.call("GET", "/v1/chats/"+rec.ID, nil, 200, &rec)
	if rec.Status != "running" {
		t.Fatal("invalid frame or over-limit signal cancelled a chat")
	}
	c.call("POST", "/v1/chats/"+rec.ID+"/cancel", nil, 200, &rec)
	if rec.Status != "cancelled" {
		t.Fatal("HTTP stop was starved")
	}
}
