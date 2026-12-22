package gateway

import (
	"encoding/json"
	"slices"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/storage"
)

func TestPagingRequiresASeparateSelectionBeforeSending(t *testing.T) {
	c, p := indexService(t)
	text := "城市展览从东门进入。" + strings.Repeat("展柜里摆放瓷器和金银首饰。", 21) + "闭馆后在北门坐车。"
	c.call("POST", "/v2/memories", memory.Edit{Text: text}, 200, nil)
	var s memory.IndexStatus
	c.call("GET", "/v2/memory-index", nil, 200, &s)
	c.call("POST", "/v2/memory-index/build", map[string]string{"snapshot": s.Snapshot}, 200, &s)
	if s.Indexed != 2 || len(p.embeddings) != 1 {
		t.Fatal("expected two parts")
	}
	<-p.embeddings
	q := "城市展览从东门进入"
	var menu memory.Lookup
	c.call("POST", "/v2/memory-index/lookup", map[string]string{"snapshot": s.Snapshot, "q": q}, 200, &menu)
	if len(p.embeddings) != 1 || len(menu.Positions) != 1 || menu.Positions[0] != (memory.Position{Part: 0, Count: 2}) {
		t.Fatal("first part not offered", menu.Positions)
	}
	<-p.embeddings
	path := "/v2/memory-index/neighbor"
	req := map[string]any{"snapshot": s.Snapshot, "q": q, "from": menu.Choices[0], "step": 1}
	var next memory.Neighbor
	c.call("POST", path, req, 200, &next)
	if next.From != menu.Choices[0] || next.Position.Part != 1 || !strings.HasSuffix(next.Excerpt, "北门坐车。") ||
		strings.Contains(next.Excerpt, "从东门") || len(p.generated)+len(p.embeddings) != 0 {
		t.Fatal("incorrect disclosure")
	}
	for _, table := range []string{"records", "dream_sources"} {
		var n int
		if err := c.api.db.DB.QueryRow("SELECT count(*) FROM " + table).Scan(&n); err != nil || n != 0 {
			t.Fatal("persisted a lookup", table, err)
		}
	}
	for _, v := range []any{false, 0, nil, 2, -1, 0.5, "1"} {
		req["step"] = v
		c.call("POST", path, req, 400, nil)
	}
	req["step"] = 1
	req["q"] = "问题变了"
	c.call("POST", path, req, 409, nil)
	req["q"] = q
	req["source"] = "client may not name a record"
	c.call("POST", path, req, 400, nil)
	delete(req, "source")
	cmd := storage.Command{RequestID: storage.ID(), Prompt: q, ModelID: modelid.Pro, UseMemory: true, MemoryIndex: s.Snapshot, MemorySelection: []string{next.Choice}}
	rec := c.chat(cmd)
	if rec.RecallRoute != "indexed_selected" || len(p.generated) != 1 || len(p.embeddings) != 0 {
		t.Fatal("unexpected inference")
	}
	got := (<-p.generated).Prompt
	if !strings.Contains(got, next.Excerpt) || strings.Contains(got, menu.Excerpts[0]) {
		t.Fatal("unexpected context")
	}
	var sources []string
	c.call("GET", "/v2/memory-index/sources/"+rec.ID, nil, 200, &sources)
	if !slices.Equal(sources, []string{next.Excerpt}) {
		t.Fatal("incorrect readback")
	}
	c.call("POST", "/v2/memory-index/clear", map[string]string{"snapshot": s.Snapshot}, 200, nil)
	c.call("POST", path, req, 409, nil)
}

func TestSelectedChatNoAutomaticFallback(t *testing.T) {
	c, p := indexService(t)
	s := readyIndex(c, p)
	query := "半夜想吃点东西"
	var lookup memory.Lookup
	c.call("POST", "/v2/memory-index/lookup", map[string]string{"snapshot": s.Snapshot, "q": query}, 200, &lookup)
	if len(lookup.Choices) != 1 || len(p.embeddings) != 1 {
		t.Fatal("missing candidate handle")
	}
	<-p.embeddings
	cmd := storage.Command{RequestID: storage.ID(), Prompt: query, ModelID: modelid.Pro, UseMemory: true,
		MemoryIndex: s.Snapshot, MemorySelection: lookup.Choices}
	data, _ := json.Marshal(cmd)
	for _, patch := range []map[string]any{
		{"memory_selection": []string{}}, {"memory_selection": []string{"broken"}}, {"memory_index": ""},
		{"use_memory": false}, {"temporary": true}, {"focused_memory": true}, {"embedding_model": "other"},
		{"memory_selection": []string{lookup.Choices[0], lookup.Choices[0]}}, {"prompt": strings.Repeat("a", 385)},
	} {
		var obj map[string]any
		if err := json.Unmarshal(data, &obj); err != nil {
			t.Fatal(err)
		}
		for k, v := range patch {
			obj[k] = v
		}
		c.call("POST", "/v1/chats", obj, 400, nil)
	}
	rec := c.chat(cmd)
	if rec.RecallRoute != "indexed_selected" || len(rec.RecallSources) != 1 || !slices.Equal(rec.MemorySelection, cmd.MemorySelection) || len(p.generated) != 1 {
		t.Fatal("did not resolve selection")
	}
	got := <-p.generated
	if got.MemoryAllowed == nil || !strings.Contains(got.Prompt, "加餐是面包") || strings.Contains(got.Prompt, "跑步") {
		t.Fatal("unexpected disclosure")
	}
	var texts []string
	c.call("GET", "/v2/memory-index/sources/"+rec.ID, nil, 200, &texts)
	if !slices.Equal(texts, lookup.Excerpts) || c.chat(cmd).ID != rec.ID {
		t.Fatal("lost selection or changed a replayed answer")
	}
	bad := cmd
	bad.MemorySelection = nil
	c.call("POST", "/v1/chats", bad, 409, nil)
	for _, change := range []string{"prompt", "choice", "cleared"} {
		bad = cmd
		bad.RequestID = storage.ID()
		switch change {
		case "prompt":
			bad.Prompt += "换个问题"
		case "choice":
			bad.MemorySelection = []string{strings.Repeat("1", 64)}
		case "cleared":
			c.call("POST", "/v2/memory-index/clear", map[string]string{"snapshot": s.Snapshot}, 200, nil)
		}
		var trial storage.Record
		c.call("POST", "/v1/chats", bad, 202, &trial)
		for n := 0; n < 160 && trial.Status == "running"; n++ {
			time.Sleep(10 * time.Millisecond)
			c.call("GET", "/v1/chats/"+trial.ID, nil, 200, &trial)
		}
		if trial.Status != "failed" || len(trial.RecallSources) != 0 || trial.Error == nil || !strings.Contains(*trial.Error, "重新查找") {
			t.Fatal("stale selection was not rejected", change, trial.Status)
		}
	}
	if len(p.generated) != 0 || len(p.embeddings) != 0 {
		t.Fatal("an automatic, stale or duplicate send was attempted")
	}
}
