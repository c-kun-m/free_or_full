package gateway

import (
	"context"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

type capture chan harness.Input

func (r capture) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	r <- in
	if strings.HasSuffix(in.Prompt, "wait") {
		<-ctx.Done()
		return harness.Response{}, ctx.Err()
	}
	return harness.Response{}, emit("response")
}

func live(t *testing.T, path string, local []string) (*client, capture, func()) {
	t.Helper()
	db, err := storage.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	provider := make(capture, 16)
	rt := harness.NewLive(db, provider, append([]string{"openai/chat", "gemini/chat"}, local...))
	jobs, err := scheduler.NewLocal(db.DB, provider, local)
	if err != nil {
		t.Fatal(err)
	}
	api, code := New(context.Background(), db, rt)
	api.RegisterAnalysis(jobs)
	c := &client{t: t, api: api}
	c.pair(code)
	return c, provider, func() { jobs.Close(); rt.Close(); db.DB.Close() }
}

func (c *client) chat(cmd storage.Command) storage.Record {
	c.t.Helper()
	var rec storage.Record
	c.call("POST", "/v1/chats", cmd, 202, &rec)
	for range 60 {
		c.call("GET", "/v1/chats/"+rec.ID, nil, 200, &rec)
		if rec.Status == "succeeded" {
			return rec
		}
		time.Sleep(10 * time.Millisecond)
	}
	c.t.Fatal(rec)
	return rec
}

func TestLiveChatRequiresChoiceAndIsolatesHistory(t *testing.T) {
	c, provider, stop := live(t, filepath.Join(t.TempDir(), "live.sqlite"), nil)
	defer stop()
	c.call("GET", policyPath, nil, 404, nil)
	c.call("POST", "/v2/demo/runs", nil, 404, nil)
	c.call("POST", "/v2/runs", nil, 404, nil)
	cmd := storage.Command{RequestID: "first", Prompt: "private note"}
	c.call("POST", "/v1/tasks", cmd, 403, nil)
	c.call("POST", "/v1/chats", cmd, 400, nil)
	cmd.ModelID = "openai/unlisted"
	c.call("POST", "/v1/chats", cmd, 400, nil)
	cmd.ModelID = "openai/chat"
	first := c.chat(cmd)
	if first.ModelID != cmd.ModelID || len((<-provider).History) != 0 {
		t.Fatal("unexpected first call")
	}
	if again := c.chat(cmd); again.ID != first.ID || len(provider) != 0 {
		t.Fatal("replayed accepted request")
	}
	cmd.ModelID = "gemini/chat"
	c.call("POST", "/v1/chats", cmd, 409, nil)
	cmd.ConversationID = first.ConversationID
	cmd.ModelID = "openai/chat"
	cmd.RequestID = "second"
	cmd.Prompt = "continue"
	c.chat(cmd)
	second := <-provider
	if !slices.Equal(second.History, []harness.Message{{Role: "user", Content: "private note"}, {Role: "assistant", Content: "response"}}) {
		t.Fatal(second)
	}
	cmd.RequestID = "third"
	cmd.ModelID = "gemini/chat"
	c.chat(cmd)
	if third := <-provider; third.Model != "gemini/chat" || len(third.History) != 0 {
		t.Fatal("sent previous provider history")
	}
}

func TestLocalAnalysisRejectsPaidModelsAndStalePolicy(t *testing.T) {
	path := filepath.Join(t.TempDir(), "live.sqlite")
	c, provider, stop := live(t, path, []string{"ollama/one", "ollama/two"})
	defer func() { stop() }()
	token := c.token
	var catalog struct {
		Models []string
		Demo   bool
	}
	c.call("GET", "/v2/models", nil, 200, &catalog)
	if catalog.Demo || !slices.Equal(catalog.Models, []string{"ollama/one", "ollama/two"}) {
		t.Fatal(catalog)
	}
	var presets map[string]budget.Policy
	c.call("GET", "/v2/background/presets", nil, 200, &presets)
	p := presets["standard"]
	p.Routes["memory"] = budget.Route{Limit: 2, Model: "openai/chat"}
	c.call("PUT", policyPath, p, 400, nil)
	p.Routes["memory"] = budget.Route{Limit: 2, Model: "ollama/two"}
	p.ModelLimits["ollama/two"] = 1
	c.call("PUT", policyPath, p, 200, &p)
	job := scheduler.Job{RequestID: "job", Category: "memory", Note: "new note", Version: p.Version}
	var run scheduler.Result
	c.call("POST", "/v2/demo/runs", job, 404, nil)
	c.call("POST", "/v2/runs", job, 202, &run)
	if out := c.wait(run.ID); out.Status != "succeeded" || out.Output != "response" {
		t.Fatal(out)
	}
	in := <-provider
	if in.Model != "ollama/two" || !strings.HasSuffix(in.Prompt, job.Note) || len(in.History) != 0 {
		t.Fatal(in)
	}
	c.call("POST", "/v2/runs", job, 202, &run)
	job.Note = "different"
	c.call("POST", "/v2/runs", job, 409, nil)
	job.RequestID = "job2"
	c.call("POST", "/v2/runs", job, 202, &run)
	if out := c.wait(run.ID); out.Reason != "model" {
		t.Fatal(out)
	}
	var latest struct{ Run *scheduler.Result }
	c.call("GET", "/v2/runs/latest", nil, 200, &latest)
	if latest.Run == nil || latest.Run.ID != run.ID {
		t.Fatal(latest)
	}
	c.chat(storage.Command{RequestID: "test", Prompt: "hello", ModelID: "openai/chat"})
	if len(provider) != 1 || (<-provider).Model != "openai/chat" {
		t.Fatal("denied run reached provider")
	}
	c.call("GET", policyPath, nil, 200, &p)
	if p.Routes["memory"].Model != "ollama/two" {
		t.Fatal("chat overwrote analysis routing")
	}
	job.RequestID = "job3"
	job.Category = "reflection"
	job.Note = "wait"
	c.call("POST", "/v2/runs", job, 202, &run)
	select {
	case <-provider:
	case <-time.After(2 * time.Second):
		t.Fatal("job did not start")
	}
	c.call("POST", "/v2/background/pause", map[string]int{"version": 1}, 200, nil)
	if out := c.wait(run.ID); out.Status != "cancelled" {
		t.Fatal(out)
	}
	job.RequestID = "job4"
	c.call("POST", "/v2/runs", job, 409, nil)
	stop()
	c, _, stop = live(t, path, []string{"ollama/one"})
	c.token = token
	var reset budget.Policy
	c.call("GET", policyPath, nil, 200, &reset)
	if reset.Enabled || reset.Version != 2 || len(reset.ModelLimits) != 1 {
		t.Fatal("obsolete policy remained enabled")
	}
	var usage budget.Usage
	c.call("GET", "/v2/usage", nil, 200, &usage)
	if usage.Today != 2 || usage.Held != 0 {
		t.Fatal(usage)
	}
}
