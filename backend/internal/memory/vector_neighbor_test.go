package memory

import (
	"context"
	"errors"
	"strings"
	"testing"

	"phoneassistant/internal/retrieval"
)

func TestNeighborOnlyOnePartWithinCurrentSource(t *testing.T) {
	f := fixtureIndex(t)
	ctx := t.Context()
	f.add("a", "无关的后条记录", nil)
	body := "桑葚采摘要穿长袖。" + strings.Repeat("果园沿河，沿步道会经过许多古树。", 38) + "集合地点是北码头。"
	entry := f.add("a", body, nil)
	f.add("a", "无关的前条记录", nil)
	f.add("b", body, nil)
	parts := retrieval.Split(entry.ID, body)
	s := f.build()
	query := "深紫色的果实"
	found, err := f.index.Lookup(ctx, "a", s.Snapshot, query)
	if err != nil || len(parts) < 3 || len(found.Choices) != 1 || len(found.Positions) != 1 ||
		found.Excerpts[0] != parts[0].Text || found.Positions[0] != (Position{0, len(parts)}) {
		t.Fatal("wrong first part", err, found.Positions)
	}
	calls := len(f.model.batches)
	first := found.Choices[0]
	f.reopen()
	step := func(id string, n, target int) Neighbor {
		t.Helper()
		page, err := f.index.Neighbor(ctx, "a", s.Snapshot, query, id, n)
		if err != nil || page.Snapshot != s.Snapshot || page.From != id || page.Choice == id ||
			page.Excerpt != parts[target].Text || page.Position != (Position{target, len(parts)}) {
			t.Fatal("wrong page", n, target, err)
		}
		return page
	}
	id := first
	for j := 1; j < len(parts); j++ {
		id = step(id, 1, j).Choice
	}
	last := id
	for j := len(parts) - 2; j >= 0; j-- {
		id = step(id, -1, j).Choice
	}
	if id != first {
		t.Fatal("lost initial choice")
	}
	evidence, err := f.index.Selected(ctx, "a", s.Snapshot, query, []string{last})
	if err != nil || len(evidence.Facts) != 1 || evidence.Facts[0] != parts[len(parts)-1].Text ||
		len(evidence.Sources) != 1 || evidence.Sources[0].Part != len(parts)-1 || !evidence.Allowed() {
		t.Fatal("sent other parts", err)
	}
	if _, err = f.index.Selected(ctx, "a", s.Snapshot, query, []string{first, last}); !errors.Is(err, Conflict) {
		t.Fatal("two parts of the same source sent", err)
	}
	reject := func(owner, token, q, id string, n int, want error) {
		t.Helper()
		p, err := f.index.Neighbor(ctx, owner, token, q, id, n)
		if !errors.Is(err, want) || p != (Neighbor{}) {
			t.Fatal("invalid neighbor disclosed", n, err)
		}
	}
	for _, n := range []int{-2, -1, 0, 2, 9999} {
		reject("a", s.Snapshot, query, first, n, Invalid)
	}
	reject("a", s.Snapshot, query, last, 1, Invalid)
	reject("b", s.Snapshot, query, first, 1, Conflict)
	reject("a", s.Corpus, query, first, 1, Conflict)
	reject("a", s.Snapshot, query+"呢", first, 1, Conflict)
	reject("a", s.Snapshot, query, strings.Repeat("0", 64), 1, Conflict)
	reject("a", s.Snapshot, query, "bad", 1, Invalid)
	c, cancel := context.WithCancel(ctx)
	cancel()
	if got, err := f.index.Neighbor(c, "a", s.Snapshot, query, first, 1); err == nil || got != (Neighbor{}) {
		t.Fatal("cancelled read")
	}
	if _, err = f.store.Save("a", entry.ID, Edit{Version: entry.Version, Text: "已经更新"}); err != nil {
		t.Fatal(err)
	}
	reject("a", s.Snapshot, query, first, 1, Conflict)
	if evidence.Allowed() || len(f.model.batches) != calls {
		t.Fatal("stale selection or unexpected model call")
	}
	reject("a", f.build().Snapshot, query, first, 1, Conflict)
}
