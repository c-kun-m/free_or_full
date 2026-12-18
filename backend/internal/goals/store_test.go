package goals

import (
	"database/sql"
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

func goalDB(t *testing.T) (*Store, *budget.Ledger, time.Time) {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "goals.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01'),('b','b',x'02')"); err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 18, 5, 0, 0, 0, time.UTC)
	ledger, err := budget.Open(db.DB, func() time.Time { return now })
	if err != nil {
		t.Fatal(err)
	}
	if _, err = memory.Open(db.DB); err != nil {
		t.Fatal(err)
	}
	store, err := Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	return store, ledger, now
}

func TestGoalStoreRequestIdentityExpiryIsolationAndTombstone(t *testing.T) {
	s, _, now := goalDB(t)
	in := Input{Request: "req", Title: "Research  tea", Method: Outline, Days: 1, Questions: []string{"tea sources"}}
	a, err := s.Create("a", in, now)
	if err != nil {
		t.Fatal(err)
	}
	replay, err := s.Create("a", in, now.Add(time.Minute))
	if err != nil || replay.ID != a.ID || replay.Expires != a.Expires {
		t.Fatal("duplicate created")
	}
	if _, err = s.Get("b", a.ID); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("other device saw goal")
	}
	b, err := s.Create("b", in, now)
	if err != nil || b.ID == a.ID {
		t.Fatal(b, err)
	}
	other := in
	other.Title = "RESEARCH tea"
	if _, err = s.Create("a", other, now); err != Conflict {
		t.Fatal(err)
	}
	other.Request = "second"
	if _, err = s.Create("a", other, now); err != Duplicate {
		t.Fatal(err)
	}
	after := now.Add(24 * time.Hour)
	fresh, err := s.Create("a", other, after)
	if err != nil || fresh.ID == a.ID {
		t.Fatal("expired topic left locked", err)
	}
	if _, err = s.Mutate("a", a.ID, after, func(g *Goal) error {
		return g.Change(Command{Version: 1, Action: "replan", Plan: &in}, after, "")
	}); err != Duplicate {
		t.Fatal("revived duplicate", err)
	}
	if err = s.Delete("a", fresh.ID, 2); err != Conflict {
		t.Fatal(err)
	}
	if err = s.Delete("b", fresh.ID, 1); err != Conflict {
		t.Fatal(err)
	}
	if err = s.Delete("a", fresh.ID, 1); err != nil {
		t.Fatal(err)
	}
	if _, err = s.Create("a", other, after); err != Conflict {
		t.Fatal("replayed deleted goal")
	}
	if _, err = s.Create("a", Input{Request: "suggest-x", Title: "spoof", Method: Manual}, now); err != Invalid {
		t.Fatal(err)
	}
}

func TestGoalSingleClaimRecoveryAndSourceRemoval(t *testing.T) {
	s, ledger, now := goalDB(t)
	p, _ := ledger.Preset("standard")
	p, err := ledger.Save("a", p)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = s.db.Exec("INSERT INTO dream_sources(id,owner,category,body,state,created) VALUES('origin','a','research','test','processed','now')"); err != nil {
		t.Fatal(err)
	}
	tx, err := s.db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	for range 2 {
		if err = Propose(tx, "a", "origin", "research local tea", now); err != nil {
			t.Fatal(err)
		}
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	list, err := s.List("a")
	if err != nil || len(list) != 1 || list[0].State != "proposed" || list[0].Automatic {
		t.Fatal(list, err)
	}
	g := list[0]
	for _, action := range []string{"accept", "arm"} {
		g, err = s.Mutate("a", g.ID, now, func(v *Goal) error {
			return v.Change(Command{Version: g.Version, Action: action, Policy: p.Version}, now, budget.Research)
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	owners, err := s.Owners(now)
	if err != nil || len(owners) != 1 || owners[0] != "a" {
		t.Fatal(owners, err)
	}
	due, err := s.Due("a", "20261218", now)
	if err != nil || due.ID != g.ID {
		t.Fatal(due, err)
	}
	results := make(chan error, 20)
	var wg sync.WaitGroup
	for range 20 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, err := s.Claim("a", g, "20261218", budget.Research, p.Version, now)
			results <- err
		}()
	}
	wg.Wait()
	close(results)
	count := 0
	for e := range results {
		if e == nil {
			count++
		} else if e != Conflict {
			t.Fatal(e)
		}
	}
	if count != 1 {
		t.Fatal(count)
	}
	restarted, err := Open(s.db)
	if err != nil {
		t.Fatal(err)
	}
	held, err := restarted.Get("a", g.ID)
	if err != nil || held.State != "held" || held.Attempts != 1 || held.Automatic || held.Steps[0].State != "held" {
		t.Fatal(held, err)
	}
	if _, err = s.db.Exec("DELETE FROM dream_sources WHERE id='origin'"); err != nil {
		t.Fatal(err)
	}
	list, err = restarted.List("a")
	if err != nil || len(list) != 0 {
		t.Fatal("dangling source goal", err)
	}
}

func TestGoalResultsOmittedOnListAndDisarmedWhenPolicyChanges(t *testing.T) {
	s, ledger, now := goalDB(t)
	p, _ := ledger.Preset("standard")
	p, err := ledger.Save("a", p)
	if err != nil {
		t.Fatal(err)
	}
	g, err := s.Create("a", Input{Request: "r", Title: "scope", Method: Outline, Questions: []string{"one", "two"}}, now)
	if err != nil {
		t.Fatal(err)
	}
	g, err = s.Mutate("a", g.ID, now, func(v *Goal) error {
		return v.Change(Command{Version: 1, Action: "arm", Policy: p.Version}, now, budget.Research)
	})
	if err != nil {
		t.Fatal(err)
	}
	g, err = s.Claim("a", g, "20261218", budget.Research, p.Version, now)
	if err != nil {
		t.Fatal(err)
	}
	g, err = s.Mutate("a", g.ID, now, func(v *Goal) error {
		return v.Finish(g.Steps[0].Run, "first result", []Reference{{Title: "source"}}, "", false, now)
	})
	if err != nil {
		t.Fatal(err)
	}
	rows, err := s.List("a")
	if err != nil || len(rows) != 1 || rows[0].Steps[0].Result != "" || len(rows[0].Steps[0].Sources) > 0 {
		t.Fatal("overshared list", err)
	}
	if _, err = s.Due("a", "20261218", now); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("same window replay")
	}
	if _, err = s.Due("a", "20261219", now); err != nil {
		t.Fatal(err)
	}
	p.Paused = true
	if _, err = ledger.Save("a", p); err != nil {
		t.Fatal(err)
	}
	next, err := s.Get("a", g.ID)
	if err != nil || next.Automatic || next.Version != g.Version+1 || next.Steps[0].Result != "first result" {
		t.Fatal(next, err)
	}
}
