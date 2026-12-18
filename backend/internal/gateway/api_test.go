package gateway

import (
	"bytes"
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

type client struct {
	t     *testing.T
	api   *API
	token string
}

func TestStreamingCannotStarveCancelOrPause(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "rate.sqlite"))
	defer stop()
	c.pair(code)
	var turn storage.Record
	c.call("POST", "/v1/chats", storage.Command{RequestID: "held", Prompt: "hold"}, 202, &turn)
	path := "/v1/chats/" + turn.ID
	// A minute of live updates, a reconnect burst, and even a client
	// exhausting both data channels still leave an independent stop path.
	for range 1200 {
		c.call("GET", path, nil, 200, nil)
	}
	c.call("GET", path, nil, 429, nil)
	for range 239 {
		c.call("GET", "/v1/info", nil, 200, nil)
	}
	c.call("GET", "/v1/info", nil, 429, nil)
	c.call("POST", path+"/cancel", nil, 200, &turn)
	if turn.Status != "cancelled" {
		t.Fatal(turn.Status)
	}
	c.call("POST", "/v2/background/pause", map[string]int{"version": 0}, 200, nil)
	for range 118 {
		c.call("POST", path+"/cancel", nil, 200, nil)
	}
	c.call("POST", path+"/cancel", nil, 429, nil)
	c.api.limits.Lock()
	c.api.reset = time.Time{}
	c.api.limits.Unlock()
	c.call("GET", path, nil, 200, nil)
	c.call("GET", "/v1/info", nil, 200, nil)
	c.call("POST", path+"/cancel", nil, 200, nil)
}

func TestUnknownDevicesDoNotReceiveStreamingAllowance(t *testing.T) {
	c, _, stop := service(t, filepath.Join(t.TempDir(), "unauthorized.sqlite"))
	defer stop()
	c.token = "not-a-paired-device"
	for range 240 {
		c.call("GET", "/v1/chats/invalid", nil, 401, nil)
	}
	c.call("GET", "/v1/chats/invalid", nil, 429, nil)
	// A separate, small public pool protects pairing.
	for range 5 {
		c.call("POST", "/v1/pairings/claim", map[string]string{}, 400, nil)
	}
	c.call("POST", "/v1/pairings/claim", map[string]string{}, 429, nil)
}

func service(t *testing.T, path string) (*client, string, func()) {
	t.Helper()
	db, err := storage.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	rt := harness.New(db, harness.DemoModel{})
	jobs, err := scheduler.New(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	api, code := New(context.Background(), db, rt)
	api.RegisterAnalysis(jobs)
	return &client{t: t, api: api}, code, func() { jobs.Close(); rt.Close(); db.DB.Close() }
}

func (c *client) call(method, path string, body any, status int, out any) {
	c.t.Helper()
	input, err := json.Marshal(body)
	if err != nil {
		c.t.Fatal(err)
	}
	r := httptest.NewRequest(method, path, bytes.NewReader(input))
	if c.token != "" {
		r.Header.Set("Authorization", "Bearer "+c.token)
	}
	w := httptest.NewRecorder()
	c.api.ServeHTTP(w, r)
	if w.Code != status {
		c.t.Fatalf("%s %s status %d: %s", method, path, w.Code, w.Body.String())
	}
	if out != nil {
		if err = json.Unmarshal(w.Body.Bytes(), out); err != nil {
			c.t.Fatal(err)
		}
	}
}
func (c *client) pair(code string) {
	var pair struct{ Token string }
	c.call("POST", "/v1/pairings/claim", map[string]string{"name": "phone", "code": code}, 201, &pair)
	if pair.Token == "" {
		c.t.Fatal("no token")
	}
	c.token = pair.Token
}

func (c *client) wait(id string) scheduler.Result {
	c.t.Helper()
	for range 100 {
		var out scheduler.Result
		c.call("GET", "/v2/runs/"+id, nil, 200, &out)
		if out.Status != "running" {
			return out
		}
		time.Sleep(10 * time.Millisecond)
	}
	c.t.Fatal("run timeout")
	return scheduler.Result{}
}
func (c *client) start(id, scenario string) scheduler.Result {
	c.t.Helper()
	var out scheduler.Result
	c.call("POST", "/v2/demo/runs", scheduler.Job{RequestID: id, Category: "memory", Scenario: scenario}, 202, &out)
	return out
}

const policyPath = "/v2/background/policy"

func TestTwoCallsRestartAndIsolation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "run.sqlite")
	c, code, stop := service(t, path)
	defer func() { stop() }()
	c.call("GET", policyPath, nil, 401, nil)
	c.pair(code)
	if r := c.start("disabled", "single"); r.Reason != "disabled" {
		t.Fatal(r)
	}
	var presets map[string]budget.Policy
	c.call("GET", "/v2/background/presets", nil, 200, &presets)
	p := presets["standard"]
	p.Daily = 2
	p.Routes["memory"] = budget.Route{Limit: 2, Model: budget.Economy}
	p.Routes["reflection"] = budget.Route{Model: budget.Economy}
	p.Routes["research"] = budget.Route{Model: budget.Research}
	c.call("PUT", policyPath, p, 200, nil)
	c.call("PUT", policyPath, p, 409, nil)
	for _, key := range []string{"first", "second"} {
		run := c.wait(c.start(key, "single").ID)
		if run.Status != "succeeded" || run.Model != budget.Economy || run.Output == "" {
			t.Fatal(run)
		}
		if repeat := c.start(key, "single"); repeat.ID != run.ID {
			t.Fatal("not idempotent")
		}
	}
	stop()
	prev := c.token
	c, code, stop = service(t, path)
	c.token = prev
	r := c.wait(c.start("third", "single").ID)
	if r.Status != "blocked" || r.Reason != "daily" {
		t.Fatal(r)
	}
	var usage budget.Usage
	c.call("GET", "/v2/usage", nil, 200, &usage)
	if usage.Today != 2 || usage.Week != 2 || usage.Held != 0 {
		t.Fatal(usage)
	}
	// A new foreground conversation must remain available even at the limit.
	c.call("POST", "/v1/chats", storage.Command{Prompt: "hello", RequestID: "chat"}, 202, nil)
	c.pair(code)
	c.call("GET", "/v2/runs/"+r.ID, nil, 404, nil)
	c.call("GET", "/v2/usage", nil, 200, &usage)
	if usage.Today != 0 {
		t.Fatal(usage)
	}
}

func TestPolicyPauseAndToolLimit(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "run.sqlite"))
	defer stop()
	c.pair(code)
	p, _ := budget.Preset("light")
	c.call("PUT", policyPath, p, 200, nil)
	if r := c.wait(c.start("uses-tool", "tool").ID); r.Reason != "per_run" {
		t.Fatal(r)
	}
	run := c.start("slow", "wait")
	var usage budget.Usage
	for range 50 {
		c.call("GET", "/v2/usage", nil, 200, &usage)
		if usage.Held == 1 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	if usage.Held != 1 {
		t.Fatal(usage)
	}
	c.call("POST", "/v2/background/pause", map[string]int{"version": 1}, 200, &p)
	if !p.Paused || p.Version != 2 {
		t.Fatal(p)
	}
	if r := c.wait(run.ID); r.Status != "cancelled" || r.Output != "" {
		t.Fatal(r)
	}
	if r := c.start("paused", "single"); r.Reason != "disabled" {
		t.Fatal(r)
	}
	c.call("POST", "/v2/background/resume", map[string]int{"version": 1}, 409, nil)
	c.call("POST", "/v2/background/resume", map[string]int{"version": 2}, 200, &p)
	if p.Paused {
		t.Fatal(p)
	}
	if r := c.wait(c.start("after", "single").ID); r.Status != "succeeded" {
		t.Fatal(r)
	}
}

func TestPairExpiryAndValidation(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "run.sqlite"))
	defer stop()
	c.api.expires = time.Now().Add(-time.Minute)
	c.call("POST", "/v1/pairings/claim", map[string]string{"code": code, "name": "phone"}, 401, nil)
	c.api.expires = time.Now().Add(time.Minute)
	c.pair(code)
	c.call("POST", "/v1/pairings/claim", map[string]string{"code": code, "name": "phone"}, 401, nil)
	c.call(http.MethodGet, "/v1/events/history?after=-1", nil, 400, nil)
	c.call("POST", "/v1/chats", map[string]any{"request_id": "r", "prompt": "hello", "device_id": "other"}, 400, nil)
	c.call("POST", "/v2/demo/runs", map[string]any{"request_id": "r", "category": "memory", "scenario": "external"}, 400, nil)
	c.call("PUT", policyPath, map[string]any{}, 400, nil)
	if _, err := c.api.db.DB.Exec("UPDATE devices SET revoked=1"); err != nil {
		t.Fatal(err)
	}
	c.call("GET", "/v1/snapshot", nil, 401, nil)
}
