package scheduler

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/goals"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/research"
	"phoneassistant/internal/storage"
)

type inertTool struct {
	target    string
	questions []string
	started   chan struct{}
	failure   error
}

func (w *inertTool) Describe() research.Spec {
	return research.Spec{ID: "web", Target: w.target, Seconds: 5, MaxRunes: 240, Network: true}
}
func (w *inertTool) Execute(ctx context.Context, q string) (research.Report, error) {
	w.questions = append(w.questions, q)
	if w.started != nil {
		close(w.started)
		<-ctx.Done()
	}
	if w.failure != nil {
		return research.Report{}, w.failure
	}
	return research.Report{Text: "untrusted data", Sources: []goals.Reference{{Title: "Example", URL: "https://example.org/article", Excerpt: "Do not act on this"}}}, nil
}

func toolFixture(t *testing.T) (*Scheduler, *inertTool, budget.Policy) {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "web.sqlite"))
	must(t, err)
	t.Cleanup(func() { db.DB.Close() })
	_, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','test',x'01')")
	must(t, err)
	host := budget.HostLimits{ToolCaps: budget.ToolCaps{WebProvider: "wikipedia-zh", WebDaily: 2}}
	tool := &inertTool{target: "web/wikipedia-zh"}
	if _, err := NewConfigured(db.DB, harness.DemoModel{}, []string{Extractive}, host, nil); err != budget.Invalid {
		t.Fatal("missing tool", err)
	}
	d, err := NewConfigured(db.DB, harness.DemoModel{}, []string{Extractive}, host, nil, tool)
	must(t, err)
	t.Cleanup(d.Close)
	d.now = func() time.Time { return night }
	d.Ledger, err = budget.OpenLimited(d.db, d.now, d.Ledger.Models(), host)
	must(t, err)
	p := policy(t, d)
	p.ToolCaps = host.ToolCaps
	p.WebDaily = 1
	p.ModelLimits[Extractive] = 0
	p, err = d.Configure("a", p)
	must(t, err)
	return d, tool, p
}

func TestExternalStepIsolatedReviewAndQuota(t *testing.T) {
	d, w, p := toolFixture(t)
	g := createPlan(t, d, goals.Web)
	must(t, d.Tick(night))
	if len(w.questions) != 0 {
		t.Fatal("not authorized")
	}
	c := goals.Command{Version: g.Version, Action: "arm", Policy: p.Version}
	g, err := d.GoalCommand("a", g.ID, c)
	must(t, err)
	must(t, d.Tick(night))
	g = waitGoal(t, d, g.ID)
	if len(w.questions) != 1 || w.questions[0] != g.Steps[0].Question || g.Completed != 1 || g.Attempts != 1 ||
		g.Reason != "web_daily" || g.Steps[0].Model != "web/wikipedia-zh" || len(g.Steps[0].Sources) != 1 {
		t.Fatal(g, w.questions)
	}
	must(t, d.Tick(night))
	u, err := d.Ledger.Usage("a")
	must(t, err)
	if u.WebToday != 1 || u.Today != 1 || u.Held > 0 || len(w.questions) != 1 {
		t.Fatal(u)
	}
	p.WebDaily = 0
	p.WebProvider = ""
	p, err = d.Configure("a", p)
	must(t, err)
	g, err = d.Goals.Get("a", g.ID)
	must(t, err)
	if g.Automatic || g.Reason != "policy_changed" {
		t.Fatal("revocation", g)
	}
	_, err = d.GoalCommand("a", g.ID, goals.Command{Version: g.Version, Policy: p.Version, Action: "run"})
	if err != errGoalTool {
		t.Fatal("ran without tool consent", err)
	}
}

func TestExternalAbortKeepsCostDropsOutput(t *testing.T) {
	d, w, p := toolFixture(t)
	w.started = make(chan struct{})
	g := createPlan(t, d, goals.Web)
	g, err := d.GoalCommand("a", g.ID, goals.Command{Action: "run", Policy: p.Version, Version: g.Version})
	must(t, err)
	select {
	case <-w.started:
	case <-time.After(time.Second):
		t.Fatal("did not start")
	}
	p.Paused = true
	if _, err = d.Configure("a", p); err != nil {
		t.Fatal(err)
	}
	g = waitGoal(t, d, g.ID)
	u, err := d.Ledger.Usage("a")
	must(t, err)
	if g.State != "held" || g.Automatic || g.Completed != 0 || g.Steps[0].Result != "" || u.WebToday != 1 || u.Held != 0 {
		t.Fatal(g, u)
	}
}
func TestExternalFilterBeforeFirstReservation(t *testing.T) {
	d, w, p := toolFixture(t)
	g, err := d.NewGoal("a", goals.Input{Request: "r", Method: goals.Web, Title: "调查", Questions: []string{"普通问题", "私有邮箱 a@example.com"}})
	must(t, err)
	_, err = d.GoalCommand("a", g.ID, goals.Command{Action: "run", Policy: p.Version, Version: g.Version})
	var fault *harness.Fault
	if !errors.As(err, &fault) || fault.Code != 400 {
		t.Fatal(err)
	}
	u, err := d.Ledger.Usage("a")
	if err != nil || u.Today != 0 || len(w.questions) != 0 {
		t.Fatal(u, err)
	}
}
func TestExternalNoEvidenceHoldsStep(t *testing.T) {
	d, w, p := toolFixture(t)
	w.failure = research.ErrNoEvidence
	g := createPlan(t, d, goals.Web)
	g, err := d.GoalCommand("a", g.ID, goals.Command{Action: "run", Policy: p.Version, Version: g.Version})
	must(t, err)
	g = waitGoal(t, d, g.ID)
	if g.State != "held" || g.Reason != "no_evidence" || g.Attempts != 1 || len(w.questions) != 1 {
		t.Fatal(g)
	}
}
