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
	"testing"
	"time"

	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/storage"
)

type traceModel struct {
	now   func() float64
	start chan struct{}
	stop  chan float64
}

func (m traceModel) Generate(ctx context.Context, _ harness.Input, _ func(string) error) (harness.Response, error) {
	m.start <- struct{}{}
	<-ctx.Done()
	m.stop <- m.now()
	return harness.Response{}, ctx.Err()
}

type stopTimeline struct{ received, authorized, ack, encoded float64 }
type traceKey struct{}

// One serial TLS client, no websockets. Use real authentication, rate limits,
// per-device gates, runtime cancellation, SQLite commit and response encoding.
// The observer lives only in this test server and never logs a credential.
func TestEvaluationGatewayLatency(t *testing.T) {
	now := benchclock.New()
	for round := 1; round <= 3; round++ {
		t.Run(fmt.Sprint(round), func(t *testing.T) {
			db, err := storage.Open(filepath.Join(t.TempDir(), "timeline.sqlite"))
			if err != nil {
				t.Fatal(err)
			}
			defer db.DB.Close()
			token := storage.ID()
			digest := sha256.Sum256([]byte(token))
			if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('trial','test',?)", digest[:]); err != nil {
				t.Fatal(err)
			}
			model := traceModel{now: now, start: make(chan struct{}, 1), stop: make(chan float64, 1)}
			rt := harness.NewLive(db, model, []string{"trial"})
			defer rt.Close()
			api, _ := New(t.Context(), db, rt)
			api.mux = http.NewServeMux()
			complete := make(chan stopTimeline, 1)
			api.route("POST /v1/chats/{id}/cancel", func(w http.ResponseWriter, r *http.Request, owner string) error {
				trace := r.Context().Value(traceKey{}).(*stopTimeline)
				trace.authorized = now()
				rec, err := rt.Cancel(owner, "chat", r.PathValue("id"))
				trace.ack = now()
				return reply(w, http.StatusOK, rec, err)
			})
			server := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				trace := &stopTimeline{received: now()}
				api.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), traceKey{}, trace)))
				trace.encoded = now()
				complete <- *trace
			}))
			defer server.Close()
			client := server.Client()
			client.Timeout = 5 * time.Second
			for i := -1; i < 100; i++ {
				key := fmt.Sprintf("trial-%d", i+1)
				rec, err := rt.Submit("trial", "chat", storage.Command{RequestID: key, ModelID: "trial", Prompt: "wait"})
				if err != nil {
					t.Fatal(err)
				}
				select {
				case <-model.start:
				case <-time.After(3 * time.Second):
					t.Fatal("provider unavailable")
				}
				req, err := http.NewRequestWithContext(t.Context(), http.MethodPost, server.URL+"/v1/chats/"+rec.ID+"/cancel", nil)
				if err != nil {
					t.Fatal(err)
				}
				req.Header.Set("Authorization", "Bearer "+token)
				start := now()
				res, err := client.Do(req)
				if err != nil {
					t.Fatal(err)
				}
				var item storage.Record
				err = json.NewDecoder(res.Body).Decode(&item)
				res.Body.Close()
				end := now()
				if err != nil || res.StatusCode != 200 || item.ID != rec.ID || item.Status != "cancelled" {
					t.Fatal("unsuccessful cancel", err, res.StatusCode)
				}
				trace := <-complete
				var stop float64
				select {
				case stop = <-model.stop:
				case <-time.After(3 * time.Second):
					t.Fatal("provider not stopped")
				}
				saved, err := db.Get("trial", "chat", item.ID)
				if err != nil || saved.Status != "cancelled" || saved.Version != item.Version {
					t.Fatal("uncommitted response", err)
				}
				if i >= 0 {
					row := map[string]any{
						"id": "PGATE", "round": round, "request": key,
						"request_ms":                 (trace.received - start) / 1000,
						"authentication_and_gate_ms": (trace.authorized - trace.received) / 1000,
						"provider_observed_ms":       (stop - trace.authorized) / 1000,
						"runtime_and_commit_ms":      (trace.ack - trace.authorized) / 1000,
						"encoding_ms":                (trace.encoded - trace.ack) / 1000,
						"response_ms":                (end - trace.encoded) / 1000,
						"round_trip_ms":              (end - start) / 1000,
					}
					event, err := json.Marshal(row)
					if err != nil {
						t.Fatal(err)
					}
					t.Logf("PA_EVAL %s", event)
				}
			}
		})
	}
}
