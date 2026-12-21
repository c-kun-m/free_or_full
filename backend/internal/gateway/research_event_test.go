package gateway

import (
	"context"
	"github.com/coder/websocket"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"
)

func TestResearchEventRequiresOptInAndNeverAdvancesChatCursor(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "study.sqlite"))
	defer stop()
	c.pair(code)
	var info struct {
		Assistant struct {
			Watch bool   `json:"research_events"`
			ID    string `json:"device_id"`
		}
	}
	c.call("GET", "/v1/info", nil, 200, &info)
	if !info.Assistant.Watch || info.Assistant.ID == "" {
		t.Fatal("capability")
	}
	type request struct {
		owner string
		ch    chan struct{}
	}
	subscriptions := make(chan request, 4)
	stopped := make(chan struct{}, 4)
	c.api.watchResults = func(owner string) (<-chan struct{}, func()) {
		pending := make(chan struct{}, 1)
		subscriptions <- request{owner, pending}
		return pending, func() { stopped <- struct{}{} }
	}
	server := httptest.NewTLSServer(c.api)
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	socket := subscribeForTest(t, c, server, "interrupt=1")
	send := func(text string) {
		t.Helper()
		if err := socket.Write(ctx, websocket.MessageText, []byte(text)); err != nil {
			t.Fatal(err)
		}
	}
	awaitStop := func() {
		t.Helper()
		select {
		case <-stopped:
		case <-ctx.Done():
			t.Fatal("watch not released")
		}
	}
	subscribe := func() request {
		t.Helper()
		send("research on")
		select {
		case req := <-subscriptions:
			if req.owner != info.Assistant.ID {
				t.Fatal("wrong subscription owner")
			}
			return req
		case <-ctx.Done():
			t.Fatal("not subscribed")
		}
		return request{}
	}
	select {
	case <-subscriptions:
		t.Fatal("subscribed without opt-in")
	case <-time.After(40 * time.Millisecond):
	}
	before := subscribe()
	before.ch <- struct{}{}
	kind, frame, err := socket.Read(ctx)
	if err != nil || kind != websocket.MessageText || string(frame) != `{"event_seq":0,"type":"research.refresh","payload":{}}` {
		t.Fatalf("unexpected data, bytes %d, err %v", len(frame), err)
	}
	send("research off")
	awaitStop()
	before.ch <- struct{}{}
	_ = subscribe()
	var history struct {
		Events []any `json:"events"`
	}
	c.call("GET", "/v1/events/history", nil, 200, &history)
	if len(history.Events) > 0 {
		t.Fatal("research pulse entered replay log")
	}
	c.call("POST", "/v2/device/revoke", map[string]bool{"confirm": true}, 200, nil)
	awaitStop()
	if _, _, err = socket.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatal("received a stale result after unsubscribe or revocation", err)
	}
}

func TestResearchSubscriptionClosedWithSocket(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "watch.sqlite"))
	defer stop()
	c.pair(code)
	closed := make(chan struct{})
	opened := make(chan struct{})
	c.api.watchResults = func(string) (<-chan struct{}, func()) {
		close(opened)
		return make(chan struct{}), func() { close(closed) }
	}
	server := httptest.NewTLSServer(c.api)
	defer server.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	socket := subscribeForTest(t, c, server, "interrupt=1")
	for range 2 {
		if err := socket.Write(ctx, websocket.MessageText, []byte("research on")); err != nil {
			t.Fatal(err)
		}
	}
	select {
	case <-opened:
	case <-ctx.Done():
		t.Fatal("missing watcher")
	}
	socket.CloseNow()
	select {
	case <-closed:
	case <-ctx.Done():
		t.Fatal("stale watcher")
	}
}
