package scheduler

import (
	"database/sql"
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/goals"
)

func createPlan(t *testing.T, d *Scheduler, method string) goals.Goal {
	t.Helper()
	g, err := d.NewGoal("a", goals.Input{Request: "r1", Method: method, Title: "市场分析", Questions: []string{"寻找产品", "调研价格", "整理证据"}})
	must(t, err)
	return g
}
func waitGoal(t *testing.T, d *Scheduler, id string) goals.Goal {
	t.Helper()
	deadline := time.Now().Add(4 * time.Second)
	for time.Now().Before(deadline) {
		d.mu.Lock()
		_, busy := d.running["a"]
		d.mu.Unlock()
		if !busy {
			g, err := d.Goals.Get("a", id)
			must(t, err)
			return g
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("goal did not finish")
	return goals.Goal{}
}
func TestScheduledGoalResumesAtCheckpoint(t *testing.T) {
	path := filepath.Join(t.TempDir(), "goals.sqlite")
	d, closeStore := openService(t, path, nil)
	defer func() { closeStore() }()
	at := night
	d.now = func() time.Time { return at }
	d.Ledger, _ = budget.OpenFor(d.db, d.now, d.Ledger.Models())
	p := policy(t, d)
	p.PerRun = 2
	p, err := d.Configure("a", p)
	must(t, err)
	g := createPlan(t, d, goals.Outline)
	if _, err = d.GoalCommand("a", g.ID, goals.Command{Version: g.Version, Action: "run", Policy: 0}); err != goals.Conflict {
		t.Fatal(err)
	}
	must(t, d.Tick(at))
	u, err := d.Ledger.Usage("a")
	if err != nil || u.Today != 0 {
		t.Fatal("unauthorized", u, err)
	}
	g, err = d.GoalCommand("a", g.ID, goals.Command{Version: g.Version, Action: "arm", Policy: p.Version})
	must(t, err)
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if e := d.Tick(at); e != nil {
				t.Error(e)
			}
		}()
	}
	wg.Wait()
	g = waitGoal(t, d, g.ID)
	if g.State != "ready" || g.Completed != 2 || g.Attempts != 2 || !g.Automatic || g.Steps[0].Result == "" {
		t.Fatal(g)
	}
	closeStore()
	d, closeStore = openService(t, path, nil)
	d.now = func() time.Time { return at }
	d.Ledger, err = budget.OpenFor(d.db, d.now, d.Ledger.Models())
	must(t, err)
	must(t, d.Tick(at))
	u, err = d.Ledger.Usage("a")
	if err != nil || u.Today != 2 {
		t.Fatal(u, err)
	}
	at = at.AddDate(0, 0, 1)
	must(t, d.Tick(at))
	after := waitGoal(t, d, g.ID)
	if after.State != "done" || after.Completed != 3 || after.Automatic || after.Steps[0].Run != g.Steps[0].Run {
		t.Fatal(after)
	}
	if _, err = d.Goals.Get("b", g.ID); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("wrong owner", err)
	}
}
func TestGoalNeverReplaysUnknownOrRevokedPolicy(t *testing.T) {
	path := filepath.Join(t.TempDir(), "goals.sqlite")
	d, stop := openService(t, path, nil)
	defer func() { stop() }()
	d.now = func() time.Time { return night }
	p, err := d.Configure("a", policy(t, d))
	must(t, err)
	g := createPlan(t, d, goals.Outline)
	arm := func() {
		g, err = d.GoalCommand("a", g.ID, goals.Command{Version: g.Version, Action: "arm", Policy: p.Version})
		must(t, err)
	}
	arm()
	p, err = d.Configure("a", p)
	must(t, err)
	g, err = d.Goals.Get("a", g.ID)
	if err != nil || g.Automatic || g.Reason != "policy_changed" {
		t.Fatal(g, err)
	}
	t.Logf(`PA_EVAL {"id":"S03","stage":"revoked","automatic":%t,"reason":%q}`, g.Automatic, g.Reason)
	arm()
	g, err = d.Goals.Claim("a", g, "20261218", Extractive, p.Version, night)
	must(t, err)
	stop()
	d, stop = openService(t, path, nil)
	d.now = func() time.Time { return night }
	must(t, d.Tick(night.AddDate(0, 0, 1)))
	current := waitGoal(t, d, g.ID)
	if current.State != "held" || current.Reason != "interrupted" || current.Automatic || current.Steps[0].State != "held" || current.Version <= g.Version {
		t.Fatal(current)
	}
	t.Logf(`PA_EVAL {"id":"S03","stage":"restart","status":%q,"automatic":%t}`, current.State, current.Automatic)
	_, err = d.GoalCommand("a", g.ID, goals.Command{Version: current.Version, Action: "retry"})
	must(t, err)
}
func TestPauseOrDeleteSuppressesLateGoalOutput(t *testing.T) {
	for _, op := range []string{"pause", "delete", "settings"} {
		t.Run(op, func(t *testing.T) {
			gate := slow{make(chan struct{}), make(chan struct{})}
			d, stop := openService(t, filepath.Join(t.TempDir(), "busy.sqlite"), gate)
			defer stop()
			defer func() {
				select {
				case <-gate.release:
				default:
					close(gate.release)
				}
			}()
			p, err := d.Configure("a", policy(t, d))
			must(t, err)
			g := createPlan(t, d, goals.Outline)
			cmd := goals.Command{Version: g.Version, Action: "run", Policy: p.Version}
			g, err = d.GoalCommand("a", g.ID, cmd)
			must(t, err)
			select {
			case <-gate.started:
			case <-time.After(2 * time.Second):
				t.Fatal("no step started")
			}
			if _, err = d.GoalCommand("a", g.ID, cmd); err != goals.Conflict {
				t.Fatal("accepted stale action", err)
			}
			if op == "settings" {
				p.Paused = true
				_, err = d.Configure("a", p)
			} else {
				_, err = d.GoalCommand("a", g.ID, goals.Command{Version: g.Version, Action: op})
			}
			must(t, err)
			close(gate.release)
			d.wg.Wait()
			after, err := d.Goals.Get("a", g.ID)
			if op == "delete" {
				if !errors.Is(err, sql.ErrNoRows) {
					t.Fatal("resurrected", after, err)
				}
				return
			}
			if err != nil || after.Completed != 0 || after.Steps[0].Result != "" || after.Attempts != 1 ||
				(op == "pause" && after.State != "paused") || (op == "settings" && after.State != "held") {
				t.Fatal(after, err)
			}
		})
	}
}
func TestGoalPaidStepCannotExceedSharedBudget(t *testing.T) {
	d, m, _, p := meteredJobs(t)
	d.now = func() time.Time { return night }
	p.Routes["memory"] = budget.Route{Limit: 0, Model: budget.Flash}
	p.Routes["research"] = budget.Route{Limit: 2, Model: budget.Flash}
	p.DailyFen = 211
	m.receipt.InputTokens = 4096
	p, err := d.Configure("a", p)
	must(t, err)
	g := createPlan(t, d, goals.Outline)
	g, err = d.GoalCommand("a", g.ID, goals.Command{Version: g.Version, Action: "run", Policy: p.Version})
	must(t, err)
	after := waitGoal(t, d, g.ID)
	if after.State != "ready" || after.Reason != "cost_daily" || after.Completed != 1 || len(m.paid) != 1 || after.Attempts != 1 {
		t.Fatal(after)
	}
	t.Logf(`PA_EVAL {"id":"S03","stage":"budget","paid":%d,"attempts":%d,"reason":%q}`, len(m.paid), after.Attempts, after.Reason)
}
