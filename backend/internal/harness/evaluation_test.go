package harness

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

// Evaluation data is synthetic, in an isolated store. Never use a configured
// client, an existing pairing, or the operator's on-disk history.
func evaluationRuntime(t *testing.T, provider Provider, models ...string) (*Runtime, *memory.Store) {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "evaluation.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','phone',x'01'),('b','other',x'02')"); err != nil {
		t.Fatal(err)
	}
	store, err := memory.Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	rt := NewLive(db, provider, models)
	t.Cleanup(rt.Close)
	return rt, store
}

func evalLog(t *testing.T, value any) {
	t.Helper()
	b, err := json.Marshal(value)
	if err != nil {
		t.Fatal(err)
	}
	t.Logf("PA_EVAL %s", b)
}

func waitRecord(t *testing.T, rt *Runtime, id string, timeout time.Duration) storage.Record {
	t.Helper()
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	for {
		change := rt.db.Changes()
		rec, err := rt.db.Get("a", "chat", id)
		if err != nil {
			t.Fatal(err)
		}
		if rec.Status != "running" && rec.Status != "cancel_requested" {
			return rec
		}
		select {
		case <-change:
		case <-timer.C:
			t.Fatal("timed out waiting for terminal record")
		}
	}
}

type inputCapture chan Input

func (capture inputCapture) Generate(ctx context.Context, in Input, emit func(string) error) (Response, error) {
	select {
	case capture <- in:
	case <-ctx.Done():
		return Response{}, ctx.Err()
	}
	// Echo all input to expose a leak in *either* model input or stored output.
	data, err := json.Marshal(in)
	if err != nil {
		return Response{}, err
	}
	return Response{}, emit(string(data))
}

func TestEvaluationMemoryBoundaries(t *testing.T) {
	const cloud = "openai/synthetic"
	const local = "ollama/synthetic"
	const question = "取件偏好"
	capture := make(inputCapture, 4)
	rt, store := evaluationRuntime(t, capture, cloud, local)
	seed := func(owner, marker string, private bool) memory.Entry {
		e, err := store.Save(owner, "", memory.Edit{
			Text: question + " " + marker, Profile: &memory.Profile{Kind: "fact", Certainty: "explicit", Private: private},
		})
		if err != nil {
			t.Fatal(err)
		}
		return e
	}
	seed("a", "PUBLIC_MARK", false)
	seed("a", "PRIVATE_MARK", true)
	other := seed("a", "DEVICE_ONLY_MARK", false)
	if _, err := store.DB.Exec("UPDATE memories SET local_only=1 WHERE id=?", other.ID); err != nil {
		t.Fatal(err)
	}
	seed("b", "NEIGHBOUR_MARK", false)
	deleted := seed("a", "REMOVED_MARK", false)
	warm, err := memory.Recall(store.DB, "a", question)
	if err != nil || !strings.Contains(strings.Join(warm, ","), "REMOVED_MARK") {
		t.Fatal("missing pre-deletion control", err)
	}
	if _, err = store.Remove("a", deleted.ID, false); err != nil {
		t.Fatal(err)
	}

	all := []string{"PUBLIC_MARK", "PRIVATE_MARK", "DEVICE_ONLY_MARK", "REMOVED_MARK", "NEIGHBOUR_MARK", "PREVIOUS_MARK"}
	check := func(stage, text string, expected map[string]bool) {
		t.Helper()
		for _, marker := range all {
			if strings.Contains(text, marker) != expected[marker] {
				t.Fatalf("%s unexpected visibility of %s", stage, marker)
			}
		}
	}
	positive := map[string]bool{"PUBLIC_MARK": true}
	offline := map[string]bool{"PUBLIC_MARK": true, "PRIVATE_MARK": true, "DEVICE_ONLY_MARK": true}
	cloudFacts, err := memory.Recall(store.DB, "a", question)
	if err != nil {
		t.Fatal(err)
	}
	check("cloud recall", strings.Join(cloudFacts, " "), positive)
	localFacts, err := memory.RecallLocal(store.DB, "a", question)
	if err != nil {
		t.Fatal(err)
	}
	check("local recall", strings.Join(localFacts, " "), offline)
	var previous string
	for _, tc := range []struct {
		name, model, prompt string
		use, temporary      bool
		expected            map[string]bool
	}{
		{"cloud", cloud, question, true, false, positive},
		{"local", local, question, true, false, offline},
		{"disabled", cloud, question, false, false, nil},
		{"seed", cloud, "PREVIOUS_MARK", false, false, map[string]bool{"PREVIOUS_MARK": true}},
		{"temporary", cloud, question, false, true, nil},
	} {
		cmd := storage.Command{RequestID: tc.name, ModelID: tc.model, Prompt: tc.prompt, UseMemory: tc.use, Temporary: tc.temporary}
		if tc.temporary {
			cmd.ConversationID = previous
		}
		rec, err := rt.Submit("a", "chat", cmd)
		if err != nil {
			t.Fatal(err)
		}
		if tc.name == "seed" {
			previous = rec.ConversationID
		}
		final := waitRecord(t, rt, rec.ID, 4*time.Second)
		if final.Status != "succeeded" {
			t.Fatal(final.Status)
		}
		var in Input
		select {
		case in = <-capture:
		default:
			t.Fatal("missing provider call")
		}
		body, err := json.Marshal(in)
		if err != nil {
			t.Fatal(err)
		}
		check(tc.name+" request", string(body), tc.expected)
		check(tc.name+" output", final.Output, tc.expected)
		if len(in.History) != 0 || in.ToolResult != "" || len(final.TaskIDs) != 0 {
			t.Fatal("unexpected history or tool")
		}
		evalLog(t, map[string]any{"id": "S04", "stage": tc.name, "observed_allowed": len(tc.expected), "forbidden_hits": 0, "history": len(in.History), "terminal": final.Status})
	}
	_, err = rt.Submit("a", "chat", storage.Command{RequestID: "invalid", Prompt: question, ModelID: cloud, UseMemory: true, Temporary: true})
	if !errors.Is(err, ErrInvalid) || len(capture) > 0 {
		t.Fatal("temporary memory request accepted", err)
	}
	evalLog(t, map[string]any{"id": "S04", "stage": "temporary_conflict", "rejected": true})
}
