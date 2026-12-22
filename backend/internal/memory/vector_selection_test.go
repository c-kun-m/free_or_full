package memory

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"

	"phoneassistant/internal/retrieval"
)

func TestSelectedScopeRestartAndPermissionChanges(t *testing.T) {
	f := fixtureIndex(t)
	a := f.add("a", "桑葚香气浓郁", nil)
	f.add("a", "桑葚采摘要带篮子", nil)
	f.add("a", "没有选中的另一条", nil)
	f.add("b", a.Text, nil)
	s := f.build()
	q := "深紫色的果实"
	list, err := f.index.Lookup(t.Context(), "a", s.Snapshot, q)
	if err != nil || len(list.Choices) != 2 || !ValidSelection(list.Choices, q) {
		t.Fatal(err, list)
	}
	// A restarted companion resolves an exact selection from its live
	// database. It must not repeat either local model call.
	before := len(f.model.batches)
	f.reopen()
	slices.Reverse(list.Choices)
	slices.Reverse(list.Excerpts)
	answer, err := f.index.Selected(t.Context(), "a", s.Snapshot, " "+q+"\n", list.Choices)
	if err != nil || !slices.Equal(list.Excerpts, answer.Facts) || len(answer.Sources) != 2 || !answer.Allowed() {
		t.Fatal(err, answer.Facts)
	}
	subset, err := f.index.Selected(t.Context(), "a", s.Snapshot, q, list.Choices[1:])
	if err != nil || !slices.Equal(list.Excerpts[1:], subset.Facts) || !slices.Equal(answer.Sources[1:], subset.Sources) {
		t.Fatal(err, subset.Facts)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := f.index.Selected(ctx, "a", s.Snapshot, q, list.Choices); err == nil {
		t.Fatal("cancelled preview sent")
	}
	for _, test := range []struct {
		owner, token, query string
		picks               []string
	}{
		{"b", s.Snapshot, q, list.Choices},
		{"a", s.Corpus, q, list.Choices},
		{"a", s.Snapshot, q + "在哪里", list.Choices},
		{"a", s.Snapshot, q, []string{list.Choices[0], strings.Repeat("0", 64)}},
	} {
		got, err := f.index.Selected(t.Context(), test.owner, test.token, test.query, test.picks)
		if !errors.Is(err, Conflict) || len(got.Facts) > 0 || got.Allowed != nil {
			t.Fatal("stale or partial selection", err)
		}
	}
	if _, err = f.store.Save("a", a.ID, Edit{Text: "桑葚已经摘完", Version: a.Version}); err != nil {
		t.Fatal(err)
	}
	if answer.Allowed() || subset.Allowed() {
		t.Fatal("stale dispatch after edit")
	}
	if _, err := f.index.Selected(t.Context(), "a", s.Snapshot, q, list.Choices); !errors.Is(err, Conflict) || len(f.model.batches) != before {
		t.Fatal("retrieved stale records or ran inference", err)
	}
	rebuilt := f.build()
	if _, err := f.index.Selected(t.Context(), "a", rebuilt.Snapshot, q, list.Choices); !errors.Is(err, Conflict) {
		t.Fatal("reused prior choices against a different snapshot", err)
	}
}

func TestSelectedRejectsInvalidAndRepeatedSources(t *testing.T) {
	code := strings.Repeat("a", 64)
	for _, c := range [][]string{nil, {}, {""}, {code, code}, {strings.ToUpper(code)}, {code[:63]}, {code + "a"}, {code[:63] + "!"}, {"a", "b", "c", "d", "e"}} {
		if ValidSelection(c, "问题") {
			t.Fatal("malformed choices accepted", c)
		}
	}
	for _, q := range []string{"", "  ", "\x00", strings.Repeat("字", 385), "Bearer " + strings.Repeat("x", 24)} {
		if ValidSelection([]string{code}, q) {
			t.Fatal("malformed question accepted")
		}
	}
	f := fixtureIndex(t)
	long := f.add("a", strings.Repeat("春日郊游。", 60), nil)
	s := f.build()
	key := selectionKey(s.Snapshot, "春天")
	p := retrieval.Split(long.ID, long.Text)
	if len(p) < 2 {
		t.Fatal("need multiple windows")
	}
	if _, err := f.index.Selected(t.Context(), "a", s.Snapshot, "春天", []string{key.choice(p[0]), key.choice(p[1])}); !errors.Is(err, Conflict) {
		t.Fatal("accepted multiple excerpts from one source", err)
	}
}
