package gateway

import (
	"path/filepath"
	"strings"
	"testing"

	"phoneassistant/internal/persona"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

func TestUsePersonalityOnlyOnNormalChat(t *testing.T) {
	c, model, stop := live(t, filepath.Join(t.TempDir(), "style.sqlite"), []string{scheduler.Extractive})
	defer stop()
	var state persona.State
	c.call("GET", "/v2/persona", nil, 200, &state)
	if state.Settings.Version != 0 || state.Settings.Enabled || len(state.Current) != 4 {
		t.Fatal(state)
	}
	old := state.Settings
	selected := old
	selected.Enabled = true
	selected.Base["independence"] = 4
	selected.Locks["independence"] = true
	c.call("PUT", "/v2/persona", selected, 200, &state)
	if state.Settings.Version != 1 {
		t.Fatal(state)
	}
	c.call("PUT", "/v2/persona", old, 409, nil)
	stale := state.Settings
	stale.Base["independence"] = 1
	c.call("PUT", "/v2/persona", stale, 409, nil)
	c.chat(storage.Command{RequestID: storage.ID(), ModelID: "openai/chat", Prompt: "请给建议"})
	if input := <-model; !strings.Contains(input.Prompt, "检查反例") || !strings.HasSuffix(input.Prompt, "请给建议") {
		t.Fatal(input)
	}
	c.chat(storage.Command{RequestID: storage.ID(), ModelID: "openai/chat", Prompt: "临时消息", Temporary: true})
	if input := <-model; input.Prompt != "临时消息" {
		t.Fatal(input)
	}
	c.call("POST", "/v2/persona/commands", persona.Command{Action: "reset", Version: 1}, 200, &state)
	if state.Settings.Enabled {
		t.Fatal("reset failed")
	}
	c.chat(storage.Command{RequestID: storage.ID(), ModelID: "openai/chat", Prompt: "新的问题"})
	if input := <-model; input.Prompt != "新的问题" {
		t.Fatal(input)
	}
}
