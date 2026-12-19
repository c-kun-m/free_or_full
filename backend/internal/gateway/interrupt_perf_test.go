//go:build evalperf

package gateway

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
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

// Both paths use the same real TLS connection pool, WSS listener and durable
// HTTP acknowledgment. Only the upstream and 80 ms database occupancy are
// controlled. No user prompt or credential belongs in the measurement.
func TestEvaluationBusyInterrupt(t *testing.T) {
	now := benchclock.New()
	for round := 1; round <= 3; round++ {
		t.Run(fmt.Sprint(round), func(t *testing.T) {
			db, err := storage.Open(filepath.Join(t.TempDir(), "wait.sqlite"))
			if err != nil {
				t.Fatal(err)
			}
			defer db.DB.Close()
			token := storage.ID()
			digest := sha256.Sum256([]byte(token))
			if _, err := db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('busy','test',?)", digest[:]); err != nil {
				t.Fatal(err)
			}
			model := traceModel{now: now, start: make(chan struct{}, 1), stop: make(chan float64, 1)}
			rt := harness.NewLive(db, model, []string{"trial"})
			defer rt.Close()
			api, _ := New(t.Context(), db, rt)
			server := httptest.NewTLSServer(api)
			defer server.Close()
			client := server.Client()
			client.Timeout = 5 * time.Second
			socket, _, err := websocket.Dial(t.Context(), "wss"+strings.TrimPrefix(server.URL, "https")+"/v1/events?interrupt=1",
				&websocket.DialOptions{HTTPClient: client, HTTPHeader: http.Header{"Authorization": {"Bearer " + token}}})
			if err != nil {
				t.Fatal(err)
			}
			defer socket.CloseNow()
			for pair := 0; pair <= 50; pair++ {
				for pos := 0; pos < 2; pos++ {
					hint := (pair+round+pos)%2 == 0
					key := fmt.Sprintf("case-%d-%d", pair, pos)
					rec, err := rt.Submit("busy", "chat", storage.Command{RequestID: key, ModelID: "trial", Prompt: "wait"})
					if err != nil {
						t.Fatal(err)
					}
					ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
					var first, terminal storage.Event
					if err := wsjson.Read(ctx, socket, &first); err != nil || first.Payload.ChatID != rec.ID || first.Payload.Status != "running" {
						cancel()
						t.Fatal("missing or incorrect start event", err)
					}
					select {
					case <-model.start:
					case <-ctx.Done():
						cancel()
						t.Fatal("model did not begin")
					}
					req, err := http.NewRequestWithContext(ctx, "POST", server.URL+"/v1/chats/"+rec.ID+"/cancel", nil)
					if err != nil {
						cancel()
						t.Fatal(err)
					}
					req.Header.Set("Authorization", "Bearer "+token)
					busy, err := db.DB.Conn(ctx)
					if err != nil {
						cancel()
						t.Fatal(err)
					}
					released := make(chan float64, 1)
					start := now()
					time.AfterFunc(80*time.Millisecond, func() {
						released <- now()
						busy.Close()
					})
					if hint {
						if err := socket.Write(ctx, websocket.MessageText, []byte("stop "+key)); err != nil {
							cancel()
							t.Fatal("could not send stop signal", err)
						}
					}
					resp, err := client.Do(req)
					if err != nil {
						cancel()
						t.Fatal(err)
					}
					var result storage.Record
					err = json.NewDecoder(resp.Body).Decode(&result)
					resp.Body.Close()
					end := now()
					if err != nil || resp.StatusCode != 200 || result.ID != rec.ID || result.Status != "cancelled" || result.Version != rec.Version+1 || result.Output != "" {
						cancel()
						t.Fatal("lost or invalid durable receipt", err)
					}
					release := <-released
					var stop float64
					select {
					case stop = <-model.stop:
					case <-ctx.Done():
						cancel()
						t.Fatal("provider missed the stop")
					}
					if err := wsjson.Read(ctx, socket, &terminal); err != nil || terminal.Payload.ChatID != rec.ID ||
						terminal.Payload.Status != "cancelled" || terminal.Seq != first.Seq+1 || terminal.Payload.Version != result.Version {
						cancel()
						t.Fatal("unexpected terminal event", err)
					}
					cancel()
					check, err := db.Get("busy", "chat", rec.ID)
					if err != nil || check.Status != "cancelled" || check.Version != result.Version || end < release {
						t.Fatal("early or non-durable acknowledgment", err)
					}
					if pair > 0 {
						event, err := json.Marshal(map[string]any{
							"id": "PBUSY", "round": round, "pair": pair, "position": pos, "signal": hint,
							"provider_ms": (stop - start) / 1000, "hold_ms": (release - start) / 1000,
							"ack_ms": (end - start) / 1000, "verified": true,
						})
						if err != nil {
							t.Fatal(err)
						}
						t.Logf("PA_EVAL %s", event)
					}
				}
			}
		})
	}
}
