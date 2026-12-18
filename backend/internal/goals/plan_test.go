package goals

import (
	"strings"
	"testing"
	"time"
)

func TestPlanBoundariesAndDependencies(t *testing.T) {
	now := time.Date(2026, 12, 18, 6, 0, 0, 0, time.UTC)
	for _, bad := range []Input{
		{}, {Method: Manual, Title: ""}, {Method: Manual, Title: "sk-" + strings.Repeat("x", 33)},
		{Method: Manual, Title: "a", Questions: []string{"b", " B "}},
		{Method: Outline, Title: "a", Questions: []string{"a", "b", "c", "d", "e", "f"}},
		{Method: Web, Title: "a", Priority: 3}, {Method: Web, Title: "a", Days: 31},
		{Method: "terminal", Title: "a"}, {Method: Codex, Title: "a", Criterion: "\x00"},
	} {
		if _, e := Build(bad, now); e != Invalid {
			t.Fatalf("invalid plan accepted: %v", bad)
		}
	}
	g, err := Build(Input{Title: "整理资料；写出建议。整理资料", Method: Manual}, now)
	if err != nil || len(g.Steps) != 2 || g.Steps[1].After != 1 {
		t.Fatal(g, err)
	}
	if err = g.Change(Command{Action: "check", Version: 1, Step: 2}, now, ""); err != Conflict {
		t.Fatal(err)
	}
	if err = g.Change(Command{Action: "check", Version: 1, Step: 1}, now, ""); err != nil {
		t.Fatal(err)
	}
	newPlan := Input{Title: g.Title, Method: Manual, Questions: []string{"整理资料", "输出提纲"}}
	if err = g.Change(Command{Action: "replan", Version: 1, Plan: &newPlan}, now, ""); err != nil || g.Completed != 1 {
		t.Fatal(err, g)
	}
	if err = g.Change(Command{Action: "check", Version: 1, Step: 2}, now.AddDate(0, 0, 8), ""); err != Conflict {
		t.Fatal("expired plan ran", err)
	}
	if err = g.Change(Command{Action: "check", Version: 1, Step: 2}, now, ""); err != nil || g.State != "done" {
		t.Fatal(err, g)
	}
}
func TestNoSelfApprovalAndFiniteRetries(t *testing.T) {
	now := time.Now()
	g, _ := Build(Input{Title: "ref", Method: Outline}, now)
	if err := g.Begin("id", "20261218", "m", 1, 1, now); err != Conflict {
		t.Fatal(err)
	}
	for i := 0; i < MaxAttempts; i++ {
		if err := g.Begin("id", "", "m", 1, 1, now); err != nil {
			t.Fatal(i, err)
		}
		if err := g.Finish("different", "answer", nil, "", false, now); err != Conflict {
			t.Fatal(err)
		}
		if err := g.Finish("id", "", nil, "broken", false, now); err != nil {
			t.Fatal(err)
		}
		err := g.Change(Command{Version: 1, Action: "retry"}, now, "")
		if i == MaxAttempts-1 && err != Conflict {
			t.Fatal("unbounded retries")
		}
	}
	if g.Attempts != MaxAttempts || g.State != "held" {
		t.Fatal(g)
	}
}
