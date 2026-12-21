package harness

import (
	"context"
	"os"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

// Use a capture provider instead of a live service. Score exactly what
// reaches Generate. Do not modify the historical A/B experiment or its keys.
func TestFocusedRetrievalAudit(t *testing.T) {
	times := 1
	if n := os.Getenv("PA_EVAL_FOCUS_LOOPS"); n != "" {
		loops, err := strconv.Atoi(n)
		if err != nil || loops < 1 || loops > 500 {
			t.Fatal("invalid measurement count")
		}
		times = loops
	}
	for _, split := range []string{"dev", "holdout"} {
		for _, c := range readMemoryCases(t, split) {
			t.Run(c.ID, func(t *testing.T) {
				for _, focused := range []bool{false, true} {
					t.Run(map[bool]string{false: "baseline", true: "focused"}[focused], func(t *testing.T) {
						auditFocusCase(t, c, split, focused, times)
					})
				}
			})
		}
	}
}

type focusAudit struct {
	calls, checked int
}

func (p *focusAudit) Generate(ctx context.Context, input Input, emit func(string) error) (Response, error) {
	p.calls++
	if input.MemoryAllowed != nil {
		if !input.MemoryAllowed() {
			return Response{}, context.Canceled
		}
		p.checked++
	}
	return Response{}, emit(input.Prompt)
}

func auditFocusCase(t *testing.T, c memoryCase, split string, focused bool, times int) {
	t.Helper()
	const model = "deepseek/synthetic-capture"
	provider := &focusAudit{}
	rt, store := evaluationRuntime(t, provider, model)
	seedMemoryCase(t, store, c)
	cmd := storage.Command{RequestID: c.ID, ModelID: model, Prompt: c.Query, Temporary: c.Temporary,
		UseMemory: !c.Temporary, FocusedMemory: focused && !c.Temporary}
	var history []Message
	expectedCalls := 1
	if c.History != "" {
		previous, err := rt.Submit("a", "chat", storage.Command{RequestID: "prior", ModelID: model, Prompt: c.History})
		if err != nil {
			t.Fatal(err)
		}
		prior := waitRecord(t, rt, previous.ID, 3*time.Second)
		if prior.Status != "succeeded" {
			t.Fatal("history rejected")
		}
		history = []Message{{Role: "user", Content: c.History}, {Role: "assistant", Content: prior.Output}}
		cmd.ConversationID = previous.ConversationID
		expectedCalls++
	}
	accepted, err := rt.Submit("a", "chat", cmd)
	if err != nil {
		t.Fatal(err)
	}
	final := waitRecord(t, rt, accepted.ID, 5*time.Second)
	rt.Close()
	if final.Status != "succeeded" || provider.calls != expectedCalls || len(final.TaskIDs) != 0 {
		t.Fatal("unexpected execution", provider.calls, final.Status)
	}
	var snippets []string
	if cmd.FocusedMemory && final.RecallRoute == "focused_empty" {
		if final.Output != memoryPrompt(c.Query, nil, true) {
			t.Fatal("missing no-evidence notice")
		}
	} else {
		snippets, err = splitPrompt(final.Output, c.Query)
		if err != nil {
			t.Fatal(err)
		}
	}
	if cmd.FocusedMemory && (len(snippets) > 0) != (final.RecallRoute == "focused") {
		t.Fatal("incorrect recall status")
	}
	if len(snippets) > 4 || (len(snippets) > 0) != (provider.checked == 1) || c.Temporary && final.Output != c.Query {
		t.Fatal("invalid scope or missing permission recheck")
	}
	spans := observeSpans(t, c, snippets, false)
	matched := map[int]bool{}
	matches := make([][]int, 0, len(spans))
	for _, span := range spans {
		matches = append(matches, span.Matched)
		for _, index := range span.Matched {
			matched[index] = true
		}
	}
	var elapsed []float64
	microseconds := benchclock.New()
	if !c.Temporary {
		for i := -1; i < times; i++ {
			start := microseconds()
			var measured []string
			if focused {
				measured, err = rt.recallFocused(t.Context(), "a", c.Query, history, false)
			} else {
				measured, err = memory.RecallContext(t.Context(), store.DB, "a", c.Query)
			}
			ms := (microseconds() - start) / 1000
			if err != nil || !slices.Equal(snippets, measured) {
				t.Fatal("measured evidence differs from captured prompt", err)
			}
			if i >= 0 {
				elapsed = append(elapsed, ms)
			}
		}
	}
	evalLog(t, map[string]any{
		"id": c.ID, "split": split, "focused": focused, "needed": len(c.Needs), "matched": len(matched),
		"temporary": c.Temporary, "snippets": len(snippets), "chars": utf8.RuneCountInString(strings.Join(snippets, "")),
		"extra_prompt_chars": utf8.RuneCountInString(final.Output) - utf8.RuneCountInString(c.Query),
		"matches":            matches, "samples_ms": elapsed, "checks": provider.checked, "calls": provider.calls - expectedCalls + 1,
	})
}
