//go:build evalmodel

package harness

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

// Neither the selector nor the capture provider receives answers or fact
// labels. The independent grader maps note positions to expected sources.
type transferCase struct {
	ID, Query string
	Notes     []string
}

type transferProbe struct{ focusAudit }

func (p *transferProbe) Generate(ctx context.Context, in Input, emit func(string) error) (Response, error) {
	if len(in.History) != 0 || in.ToolResult != "" || len(in.ImageJPEG) != 0 {
		return Response{}, errors.New("non-isolated transfer request")
	}
	return p.focusAudit.Generate(ctx, in, emit)
}

func TestFocusedTransferAudit(t *testing.T) {
	suites := os.Getenv("PA_EVAL_TRANSFER")
	if suites == "" {
		t.Skip("requires a synthetic transfer suite")
	}
	archive := os.Getenv("PA_EVAL_ARCHIVE")
	if archive != "0" && archive != "768" {
		t.Fatal("invalid archive size")
	}
	seen := map[string]bool{}
	for _, suite := range strings.Split(suites, ",") {
		switch suite {
		case "memory", "holdout", "confirmation", "growth", "scope":
		default:
			t.Fatal("unknown transfer suite")
		}
		if seen[suite] {
			t.Fatal("duplicate transfer suite")
		}
		seen[suite] = true
		raw, err := os.ReadFile(filepath.Join("..", "gateway", "testdata", "local-"+suite+".json"))
		var rows []transferCase
		if err != nil || json.Unmarshal(raw, &rows) != nil || len(rows) == 0 {
			t.Fatal("invalid transfer fixture")
		}
		for _, row := range rows {
			t.Run(suite+"/"+row.ID, func(t *testing.T) { captureTransfer(t, suite, row, archive == "768") })
		}
	}
}

func captureTransfer(t *testing.T, suite string, row transferCase, archive bool) {
	const model = "deepseek/synthetic-capture"
	probe := &transferProbe{}
	rt, store := evaluationRuntime(t, probe, model)
	sources := map[string]int{}
	count := 0
	if archive {
		var err error
		count, err = memory.SeedEvaluationArchive(store.DB, "a")
		if err != nil || count != 768 {
			t.Fatal("could not seed trial archive")
		}
		for i := range count {
			sources[memory.EvaluationArchiveText(i)] = -1 - i
		}
	}
	for i, note := range row.Notes {
		if _, present := sources[note]; present {
			t.Fatal("ambiguous fixture source")
		}
		item, err := store.Save("a", "", memory.Edit{Text: note})
		if err != nil || item.Text != note {
			t.Fatal("fixture note missing or altered")
		}
		sources[note] = i
	}

	// Also measure the plain topic search separately. This is a diagnostic
	// upper bound for selection without query expansion, not a model input.
	pool, err := memory.FocusedCandidates(t.Context(), store.DB, "a", retrievalTopic(row.Query), false)
	if err != nil || len(pool) > 16 {
		t.Fatal("invalid literal candidate pool")
	}
	toPositions := func(bodies []string) []int {
		positions := make([]int, 0, len(bodies))
		for _, body := range bodies {
			pos, found := sources[body]
			if !found {
				t.Fatal("unattributed source")
			}
			positions = append(positions, pos)
		}
		return positions
	}
	literal := toPositions(pool)

	// Fresh conversations share the exact same memory index, including the
	// order of equally relevant records. Only the per-turn flag changes.
	for _, variant := range []string{"baseline", "focused"} {
		t.Run(variant, func(t *testing.T) {
			calls, checks := probe.calls, probe.checked
			focused := variant == "focused"
			cmd := storage.Command{RequestID: "transfer-" + variant, Prompt: row.Query, ModelID: model, UseMemory: true, FocusedMemory: focused}
			accepted, err := rt.Submit("a", "chat", cmd)
			if err != nil {
				t.Fatal("turn not accepted")
			}
			final := waitRecord(t, rt, accepted.ID, 5*time.Second)
			if final.Status != "succeeded" || len(final.TaskIDs) != 0 || probe.calls != calls+1 {
				t.Fatal("unexpected execution")
			}
			var snippets []string
			if focused && final.RecallRoute == "focused_empty" {
				if final.Output != memoryPrompt(row.Query, nil, true) {
					t.Fatal("missing no-evidence notice")
				}
			} else {
				snippets, err = splitPrompt(final.Output, row.Query)
				if err != nil {
					t.Fatal(err)
				}
			}
			if len(snippets) > 4 || (len(snippets) > 0) != (probe.checked-checks == 1) ||
				focused && (len(snippets) > 0) != (final.RecallRoute == "focused") || !focused && final.RecallRoute != "" {
				t.Fatal("unexpected context, route or permission check")
			}
			evalLog(t, map[string]any{
				"id": row.ID, "suite": suite, "variant": variant, "source_indices": toPositions(snippets), "literal_pool": literal,
				"archive": count, "calls": probe.calls - calls, "checks": probe.checked - checks,
				"chars":              utf8.RuneCountInString(strings.Join(snippets, "")),
				"extra_prompt_chars": utf8.RuneCountInString(final.Output) - utf8.RuneCountInString(row.Query),
			})
		})
	}
}
