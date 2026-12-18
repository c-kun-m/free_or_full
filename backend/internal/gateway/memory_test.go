package gateway

import (
	"path/filepath"
	"strings"
	"testing"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

func TestMemoryReviewAndOptInRecall(t *testing.T) {
	c, model, stop := live(t, filepath.Join(t.TempDir(), "mem.sqlite"), []string{scheduler.Extractive})
	defer stop()
	var item memory.Entry
	c.call("POST", "/v2/memories", memory.Edit{Text: "我喜欢无糖咖啡"}, 200, &item)
	var list []memory.Entry
	c.call("GET", "/v2/memories?q=咖啡", nil, 200, &list)
	if len(list) != 1 || item.State != "confirmed" || item.Version != 1 {
		t.Fatal(list)
	}
	ask := func(use bool, query string) string {
		c.chat(storage.Command{RequestID: storage.ID(), ModelID: "openai/chat", Prompt: query, UseMemory: use})
		return (<-model).Prompt
	}
	if got := ask(false, "咖啡怎么喝"); got != "咖啡怎么喝" {
		t.Fatal(got)
	}
	if got := ask(true, "咖啡怎么喝"); !strings.Contains(got, item.Text) {
		t.Fatal(got)
	}
	c.call("PUT", "/v2/memories/"+item.ID, memory.Edit{Version: 0, Text: "bad"}, 409, nil)
	c.call("PUT", "/v2/memories/"+item.ID, memory.Edit{Version: 1, Text: "更喜欢红茶"}, 200, &item)
	if got := ask(true, "咖啡怎么喝"); got != "咖啡怎么喝" {
		t.Fatal(got)
	}
	if got := ask(true, "红茶怎么喝"); !strings.Contains(got, item.Text) {
		t.Fatal(got)
	}
	c.call("POST", "/v2/memories/"+item.ID+"/commands", map[string]string{"action": "delete"}, 200, nil)
	if got := ask(true, "红茶怎么喝"); got != "红茶怎么喝" {
		t.Fatal(got)
	}
	c.call("POST", "/v2/memories", memory.Edit{Text: "sk-" + strings.Repeat("X", 25)}, 400, nil)
	c.call("POST", "/v1/chats", storage.Command{RequestID: "x", ModelID: "openai/chat", Prompt: "q", UseMemory: true, Temporary: true}, 400, nil)
}

func TestLocalMemoryNeverReachesCloudChat(t *testing.T) {
	c, model, stop := live(t, filepath.Join(t.TempDir(), "scope.sqlite"), []string{"ollama/local"})
	defer stop()
	var owner string
	if err := c.api.db.DB.QueryRow("SELECT id FROM devices").Scan(&owner); err != nil {
		t.Fatal(err)
	}
	var ordinary memory.Entry
	c.call("POST", "/v2/memories", memory.Edit{Text: "红茶偏好"}, 200, &ordinary)
	tx, err := c.api.db.DB.Begin()
	if err != nil {
		t.Fatal(err)
	}
	defer tx.Rollback()
	// A local block of four results cannot consume all cloud ranking slots.
	for range 4 {
		if err = memory.Draft(tx, owner, storage.ID(), "research", "红茶参考资料", true); err != nil {
			t.Fatal(err)
		}
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	var entries []memory.Entry
	c.call("GET", "/v2/memories", nil, 200, &entries)
	if len(entries) != 5 {
		t.Fatal(entries)
	}
	for _, e := range entries {
		if e.ID == ordinary.ID {
			continue
		}
		if !e.LocalOnly {
			t.Fatal(e)
		}
		c.call("PUT", "/v2/memories/"+e.ID, memory.Edit{Version: e.Version, Text: e.Text}, 200, nil)
	}
	for _, q := range []string{"红茶", "茶？"} {
		for _, id := range []string{"ollama/local", "openai/chat", "gemini/chat"} {
			c.chat(storage.Command{RequestID: storage.ID(), ModelID: id, Prompt: q, UseMemory: true})
			in := <-model
			if id == "ollama/local" {
				if !strings.Contains(in.Prompt, "参考资料") {
					t.Fatal("local snippet missing")
				}
			} else if strings.Contains(in.Prompt, "参考资料") || !strings.Contains(in.Prompt, ordinary.Text) {
				t.Fatal("incorrect cloud filtering", in)
			}
		}
	}
}

func TestOnlyAuthorizedNewChatsBecomeSources(t *testing.T) {
	c, model, stop := live(t, filepath.Join(t.TempDir(), "mem.sqlite"), []string{scheduler.Extractive})
	defer stop()
	var sources []memory.Source
	count := func(n int) {
		t.Helper()
		c.call("GET", "/v2/dreams/sources", nil, 200, &sources)
		if len(sources) != n {
			t.Fatalf("got %+v expected %d", sources, n)
		}
	}
	send := func(prompt string, temp bool) storage.Record {
		turn := c.chat(storage.Command{RequestID: storage.ID(), ModelID: "openai/chat", Prompt: prompt, Temporary: temp})
		<-model
		return turn
	}
	send("older conversation", false)
	var presets map[string]budget.Policy
	c.call("GET", "/v2/background/presets", nil, 200, &presets)
	p := presets["standard"]
	p.DreamEnabled = true
	p.DreamAt = "25:12"
	c.call("PUT", policyPath, p, 400, nil)
	p.DreamAt = "03:30"
	c.call("PUT", policyPath, p, 200, &p)
	send("no consent", false)
	count(0)
	p.CollectChats = true
	c.call("PUT", policyPath, p, 200, &p)
	send("temporary", true)
	send("sk-"+strings.Repeat("a", 20), false)
	count(0)
	turn := send("regular", false)
	count(1)
	if sources[0].Chat != turn.ID || sources[0].Text != "regular" {
		t.Fatal(sources)
	}
	p.CollectChats = false
	c.call("PUT", policyPath, p, 200, &p)
	count(0)
	note := memory.Note{Request: "retry", Category: "research", Text: "一个新问题"}
	c.call("POST", "/v2/dreams/sources", note, 202, nil)
	c.call("POST", "/v2/dreams/sources", note, 202, nil)
	count(1)
	note.Text = "different content"
	c.call("POST", "/v2/dreams/sources", note, 409, nil)
	c.call("POST", "/v2/dreams/sources/"+sources[0].ID+"/commands", map[string]string{"action": "delete"}, 200, nil)
	count(0)
}
