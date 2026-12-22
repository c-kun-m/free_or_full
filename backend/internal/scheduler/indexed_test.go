package scheduler

import (
	"context"
	"errors"
	"slices"
	"strings"
	"testing"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/goals"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/research"
)

type indexedProbe struct {
	testLibrary
	available bool
	requests  []string
	changed   bool
}

func (p *indexedProbe) HasIndex() bool { return p.available }
func (p *indexedProbe) SearchIndexed(ctx context.Context, q string) (research.IndexedResult, error) {
	p.requests = append(p.requests, q)
	return research.IndexedResult{Hits: []research.Hit{{Title: "目录.md", Snippet: "本机文档内容"}}, Notice: "本次使用本地混合检索。",
		Check: func(ctx context.Context) bool { return !p.changed && ctx.Err() == nil }}, nil
}

func TestHybridLibraryRequiresItsOwnGoalAndAllowance(t *testing.T) {
	d, m, _, p := meteredJobs(t)
	lib := &indexedProbe{}
	d.library = lib
	p.LibraryDaily = 1
	p.PerRun = 1
	p, err := d.Configure("a", p)
	must(t, err)
	g, err := d.NewGoal("a", goals.Input{Request: "one", Method: goals.HybridLibrary, Title: "不交给检索模型的项目名", Criterion: "私有标准", Questions: []string{"茶树怎样修剪"}})
	must(t, err)
	run := goals.Command{Action: "run", Version: g.Version, Policy: p.Version}
	if _, err = d.GoalCommand("a", g.ID, run); !errors.Is(err, errGoalTool) {
		t.Fatal("host disabled", err)
	}
	lib.available = true
	_, err = d.GoalCommand("a", g.ID, run)
	must(t, err)
	result := waitGoal(t, d, g.ID)
	if result.State != "done" || len(m.local) != 1 || len(m.paid) != 0 || len(lib.queries) != 0 ||
		!slices.Equal(lib.requests, []string{"茶树怎样修剪"}) || !strings.Contains(result.Steps[0].Result, "混合检索") ||
		!strings.Contains(m.local[0].Prompt, "本机文档内容") || m.local[0].MemoryAllowed == nil {
		t.Fatal(result, lib.requests)
	}
	second := createPlan(t, d, goals.HybridLibrary)
	_, err = d.GoalCommand("a", second.ID, goals.Command{Action: "run", Version: second.Version, Policy: p.Version})
	must(t, err)
	blocked := waitGoal(t, d, second.ID)
	u, err := d.Ledger.Usage("a")
	must(t, err)
	if blocked.Reason != "library_daily" || u.Today != 1 || u.LibraryToday != 1 || u.MonthMicro != 0 || len(lib.requests) != 1 {
		t.Fatal(blocked.Reason, u)
	}
}

func TestHybridLibraryChecksFreshInputsAndExcludesBatches(t *testing.T) {
	d, m, _, p := meteredJobs(t)
	lib := &indexedProbe{available: true, changed: true}
	d.library = lib
	p.LibraryDaily = 2
	p, err := d.Configure("a", p)
	must(t, err)
	g := createPlan(t, d, goals.HybridLibrary)
	if _, err = d.GoalCommand("a", g.ID, goals.Command{Action: "run", Policy: p.Version, Version: g.Version}); err != nil {
		t.Fatal(err)
	}
	result := waitGoal(t, d, g.ID)
	if result.State == "done" || len(lib.requests) != 1 || len(m.local) != 0 {
		t.Fatal("released stale sources", result)
	}
	request := Result{Job: Job{Category: "research", Note: "question"}, Model: "ollama/test", Policy: p.Version}
	if _, err = d.generate(t.Context(), "a", p, request, "prompt", []memory.Source{{Text: "private"}}, true); !errors.Is(err, errLibrary) {
		t.Fatal("source batch forwarded", err)
	}
	costly := p
	costly.Routes["research"] = budget.Route{Model: budget.Flash, Limit: 1}
	if d.goalRoute(g, costly, false) == nil || len(lib.requests) != 1 || len(m.paid) > 0 {
		t.Fatal("paid path enabled")
	}
}

func TestAutomaticResearchKeepsPreviousDisclosureScope(t *testing.T) {
	d, _, _, p := meteredJobs(t)
	lib := &indexedProbe{available: true}
	d.library = lib
	p.LibraryDaily = 1
	_, err := d.Configure("a", p)
	must(t, err)
	enqueue(t, d, "research")
	must(t, d.Tick(night))
	if r := ready(t, d); r.Status != "succeeded" || len(lib.requests) != 0 || len(lib.queries) != 1 {
		t.Fatal(r, lib)
	}
}
