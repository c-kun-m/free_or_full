//go:build evalperf

package gateway

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/storage"
)

// The only simulated part is the upstream. Use a stable, nonempty first chunk
// and pause between subsequent chunks. The interrupt case deliberately tries
// to send a late chunk after the runtime signals cancellation.
type deliverySource struct {
	now          func() float64
	began        chan float64
	lateRejected chan bool
}

func (m deliverySource) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	var empty harness.Response
	m.began <- m.now()
	if err := emit("明天"); err != nil {
		return empty, err
	}
	switch in.Prompt {
	case "short":
		return empty, emit("见。")
	case "stop":
		<-ctx.Done()
		m.lateRejected <- errors.Is(emit("迟到内容"), context.Canceled)
		return empty, ctx.Err()
	case "stream":
		for _, part := range []string{"早上", "八点", "出发", "，", "记得", "带", "雨伞", "。"} {
			select {
			case <-ctx.Done():
				return empty, ctx.Err()
			case <-time.After(25 * time.Millisecond):
				if err := emit(part); err != nil {
					return empty, err
				}
			}
		}
		return empty, nil
	}
	return empty, errors.New("unknown delivery test")
}

type deliveryClient struct {
	server *httptest.Server
	socket *websocket.Conn
	token  string
	seq    int64
}

func (c *deliveryClient) request(t *testing.T, ctx context.Context, method, path string, cmd *storage.Command, status int) storage.Record {
	t.Helper()
	var body io.Reader
	if cmd != nil {
		data, err := json.Marshal(cmd)
		if err != nil {
			t.Fatal(err)
		}
		body = bytes.NewReader(data)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.server.URL+path, body)
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer "+c.token)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	res, err := c.server.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	var r storage.Record
	if res.StatusCode != status {
		t.Fatal(method, "unexpected status", res.StatusCode)
	}
	if err = json.NewDecoder(res.Body).Decode(&r); err != nil {
		t.Fatal(err)
	}
	return r
}

// Follow the version check in AssistantModel.resume. A state notification
// never counts as text. The timer stops only after decoding a nonempty GET.
func (c *deliveryClient) trial(t *testing.T, db *storage.Store, m deliverySource, kind string, round, index int) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	cmd := storage.Command{RequestID: fmt.Sprintf("read-%d", index), Prompt: kind, ModelID: "trial"}
	start := m.now()
	current := c.request(t, ctx, "POST", "/v1/chats", &cmd, 202)
	accepted := m.now()
	if current.Status != "running" || current.Output != "" || current.ID == "" || current.Version != 1 || current.RequestID != cmd.RequestID {
		t.Fatal("unexpected acceptance")
	}
	id := current.ID
	path := "/v1/chats/" + id
	var first, finished, stopAck float64
	var reads, version int
	for {
		var e storage.Event
		if err := wsjson.Read(ctx, c.socket, &e); err != nil {
			t.Fatal(err)
		}
		if e.Seq != c.seq+1 || e.Type != "chat.updated" || e.Payload.ChatID != id || e.Payload.Version != version+1 {
			t.Fatal("missing or reordered event")
		}
		c.seq, version = e.Seq, e.Payload.Version
		if version > current.Version {
			next := c.request(t, ctx, "GET", path, nil, 200)
			readAt := m.now()
			reads++
			if next.Version < version || next.ID != id || !strings.HasPrefix(next.Output, current.Output) {
				t.Fatal("version or text regressed")
			}
			current = next
			if first == 0 && strings.TrimSpace(current.Output) != "" {
				first = readAt
				if kind == "stop" {
					if current.Status != "running" {
						t.Fatal("stopped too late")
					}
					ack := c.request(t, ctx, "POST", path+"/cancel", nil, 200)
					stopAck = m.now() - first
					if ack.ID != id || ack.Status != "cancelled" || ack.Output != current.Output {
						t.Fatal("unexpected stop result")
					}
					current = ack
				}
			}
			if current.Status != "running" {
				finished = readAt
			}
		}
		// A GET or a stop receipt may overtake an event. Drain exactly up to
		// the committed final version before reusing the same connection.
		if version == current.Version && current.Status != "running" {
			if e.Payload.Status != current.Status {
				t.Fatal("event/record mismatch")
			}
			break
		}
	}
	want, status := "明天见。", "succeeded"
	if kind == "stream" {
		want = "明天早上八点出发，记得带雨伞。"
	}
	if kind == "stop" {
		want, status = "明天", "cancelled"
		finished = first + stopAck
		select {
		case ok := <-m.lateRejected:
			if !ok {
				t.Fatal("late output accepted")
			}
		case <-ctx.Done():
			t.Fatal("provider did not stop")
		}
	}
	var upstream float64
	select {
	case upstream = <-m.began:
	case <-ctx.Done():
		t.Fatal("provider did not emit")
	}
	saved, err := db.Get("trial", "chat", id)
	if err != nil || current.Status != status || saved.Status != status || current.Output != want || saved.Output != want || saved.Version != version ||
		upstream < start || first < upstream || finished < first || first < accepted {
		t.Fatal("lost, late or inconsistent reply", err)
	}
	if index == 0 {
		return
	}
	row, err := json.Marshal(map[string]any{
		"id": "PREAD", "kind": kind, "round": round, "sample": index,
		"accepted_ms": (accepted - start) / 1000, "upstream_ms": (upstream - start) / 1000, "first_ms": (first - start) / 1000,
		"delivery_ms": (first - upstream) / 1000, "complete_ms": (finished - start) / 1000, "stop_ack_ms": stopAck / 1000,
		"reads": reads, "versions": version,
	})
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("PA_EVAL %s", row)
}

func TestEvaluationTextDelivery(t *testing.T) {
	rounds, samples := 3, 100
	if testing.Short() {
		rounds, samples = 1, 2
	}
	for round := 1; round <= rounds; round++ {
		for _, kind := range []string{"short", "stream", "stop"} {
			t.Run(fmt.Sprintf("%s-%d", kind, round), func(t *testing.T) {
				db, err := storage.Open(filepath.Join(t.TempDir(), "delivery.sqlite"))
				if err != nil {
					t.Fatal(err)
				}
				defer db.DB.Close()
				token := storage.ID()
				digest := sha256.Sum256([]byte(token))
				if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('trial','test',?)", digest[:]); err != nil {
					t.Fatal(err)
				}
				m := deliverySource{benchclock.New(), make(chan float64, 1), make(chan bool, 1)}
				rt := harness.NewLive(db, m, []string{"trial"})
				defer rt.Close()
				api, _ := New(t.Context(), db, rt)
				server := httptest.NewTLSServer(api)
				defer server.Close()
				ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
				defer cancel()
				socket, _, err := websocket.Dial(ctx, "wss"+strings.TrimPrefix(server.URL, "https")+"/v1/events?after=0",
					&websocket.DialOptions{HTTPClient: server.Client(), HTTPHeader: http.Header{"Authorization": []string{"Bearer " + token}}})
				if err != nil {
					t.Fatal(err)
				}
				defer socket.CloseNow()
				c := deliveryClient{server: server, socket: socket, token: token}
				for i := 0; i <= samples; i++ {
					c.trial(t, db, m, kind, round, i)
				}
			})
		}
	}
}
