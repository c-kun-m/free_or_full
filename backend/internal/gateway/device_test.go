package gateway

import (
	"context"
	"crypto/sha256"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"phoneassistant/internal/budget"
	"phoneassistant/internal/storage"
)

func TestRevokeStopsLiveStreamsQueueAndDreamAndSurvivesRestart(t *testing.T) {
	path := filepath.Join(t.TempDir(), "paired.sqlite")
	c, code, stop := service(t, path)
	defer func() { stop() }()
	c.pair(code)
	const pathRevoke = "/v2/device/revoke"
	c.call("POST", pathRevoke, map[string]any{"owner": "other", "confirm": true}, 400, nil)
	c.call("POST", pathRevoke, map[string]any{"confirm": false}, 400, nil)
	var info struct {
		Assistant struct {
			ID  string `json:"device_id"`
			Can bool   `json:"device_revoke"`
		}
	}
	c.call("GET", "/v1/info", nil, 200, &info)
	if !info.Assistant.Can || len(info.Assistant.ID) != 36 {
		t.Fatal(info)
	}
	second := client{t: t, api: c.api, token: "isolated"}
	digest := sha256.Sum256([]byte(second.token))
	db := c.api.db
	if _, err := db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES(?,?,?)", storage.ID(), "other", digest[:]); err != nil {
		t.Fatal(err)
	}
	p, _ := budget.Preset("standard")
	c.call("PUT", policyPath, p, 200, nil)
	job := c.start("paused-work", "wait")
	var chat, active, queued storage.Record
	c.call("POST", "/v1/chats", storage.Command{RequestID: "one", Prompt: "hold"}, 202, &chat)
	c.call("POST", "/v1/tasks", storage.Command{RequestID: "two", Prompt: "hold"}, 202, &active)
	c.call("POST", "/v1/tasks", storage.Command{RequestID: "three", Prompt: "hold"}, 202, &queued)
	srv := httptest.NewServer(c.api)
	defer srv.Close()
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	sock, _, err := websocket.Dial(ctx, "ws"+strings.TrimPrefix(srv.URL, "http")+"/v1/events?after=999999", &websocket.DialOptions{HTTPHeader: http.Header{"Authorization": []string{"Bearer " + c.token}}})
	if err != nil {
		t.Fatal(err)
	}
	defer sock.CloseNow()
	c.call("POST", pathRevoke, map[string]bool{"confirm": true}, 200, nil)
	if _, _, err = sock.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatal("old event channel still live", err)
	}
	c.call("GET", "/v1/snapshot", nil, 401, nil)
	c.call("POST", "/v1/chats", storage.Command{RequestID: "new", Prompt: "never start"}, 401, nil)
	c.call("POST", pathRevoke, map[string]bool{"confirm": true}, 401, nil)
	second.call("GET", "/v1/info", nil, 200, nil)
	deadline := time.Now().Add(time.Second * 2)
	for _, r := range []storage.Record{chat, active, queued} {
		for {
			stored, err := db.Get(info.Assistant.ID, r.Kind(), r.ID)
			if err != nil {
				t.Fatal(err)
			}
			if stored.Status == "cancelled" {
				break
			}
			if time.Now().After(deadline) {
				t.Fatal(r.Kind(), stored.Status)
			}
			time.Sleep(10 * time.Millisecond)
		}
	}
	for {
		var status string
		if err = db.DB.QueryRow("SELECT state FROM demo_jobs WHERE id=?", job.ID).Scan(&status); err != nil {
			t.Fatal(err)
		}
		if status == "cancelled" {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("background job not cancelled", status)
		}
		time.Sleep(10 * time.Millisecond)
	}
	token := c.token
	stop()
	c, _, stop = service(t, path)
	c.token = token
	c.call("GET", "/v1/info", nil, 401, nil)
	c.token = second.token
	c.call("GET", "/v1/info", nil, 200, nil)
}
