package scheduler

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/storage"
)

var night = time.Date(2026, 12, 18, 2, 0, 0, 0, zone)

func must(t *testing.T, err error) {
	t.Helper()
	if err != nil {
		t.Fatal(err)
	}
}
func openService(t *testing.T, path string, provider harness.Provider) (*Scheduler, func()) {
	t.Helper()
	db, err := storage.Open(path)
	must(t, err)
	_, err = db.DB.Exec("INSERT OR IGNORE INTO devices(id,name,digest) VALUES('a','a',x'01'),('b','b',x'02')")
	must(t, err)
	models := []string{Extractive}
	if provider != nil {
		models = []string{"ollama/test"}
	}
	jobs, err := NewLocal(db.DB, provider, models)
	must(t, err)
	return jobs, func() { jobs.Close(); db.DB.Close() }
}
func policy(t *testing.T, d *Scheduler) budget.Policy {
	t.Helper()
	p, err := d.Ledger.Preset("standard")
	must(t, err)
	p.DreamEnabled = true
	return p
}
func enqueue(t *testing.T, d *Scheduler, category string) memory.Source {
	t.Helper()
	src, err := d.Memory.Enqueue("a", memory.Note{Category: category, Request: storage.ID(), Text: "喜欢无糖咖啡"})
	must(t, err)
	return src
}
func ready(t *testing.T, d *Scheduler) *Result {
	t.Helper()
	for range 200 {
		r, err := d.Latest("a")
		must(t, err)
		if r != nil && r.Status != "running" {
			return r
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatal("unfinished job")
	return nil
}

func TestDreamGateReviewRestartAndInvalidation(t *testing.T) {
	path := filepath.Join(t.TempDir(), "test.sqlite")
	d, stop := openService(t, path, nil)
	defer func() { stop() }()
	src := enqueue(t, d, "memory")
	must(t, d.Tick(night))
	if r, err := d.Latest("a"); r != nil || err != nil {
		t.Fatal("ran without opt-in")
	}
	p := policy(t, d)
	_, err := d.Configure("a", p)
	must(t, err)
	must(t, d.Tick(night.Add(-time.Minute)))
	if r, _ := d.Latest("a"); r != nil {
		t.Fatal("ran too early")
	}
	var checks sync.WaitGroup
	for range 8 {
		checks.Add(1)
		go func() {
			defer checks.Done()
			if err := d.Tick(night.UTC()); err != nil {
				t.Error(err)
			}
		}()
	}
	checks.Wait()
	r := ready(t, d)
	if r.Status != "succeeded" || r.Output != "" || r.Note != "" || !r.Scheduled {
		t.Fatal(r)
	}
	usage, err := d.Ledger.Usage("a")
	must(t, err)
	if usage.Today != 1 {
		t.Fatal(usage)
	}
	entries, err := d.Memory.List("a", "")
	must(t, err)
	if len(entries) != 1 || entries[0].State != "pending" || entries[0].Run != r.ID {
		t.Fatal(entries)
	}
	if facts, err := memory.Recall(d.db, "a", "咖啡"); err != nil || len(facts) != 0 {
		t.Fatal("used unapproved draft")
	}
	linked, err := d.Memory.Sources("a", r.ID)
	must(t, err)
	if len(linked) != 1 || linked[0].ID != src.ID {
		t.Fatal(linked)
	}
	if err := d.Remove("b", src.ID, true); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal(err)
	}
	entry, err := d.Memory.Save("a", entries[0].ID, memory.Edit{Text: "喜欢咖啡", Version: 1})
	must(t, err)
	if entry.State != "confirmed" {
		t.Fatal(entry)
	}
	enqueue(t, d, "memory")
	stop()
	d, stop = openService(t, path, nil)
	must(t, d.Tick(night.Add(time.Hour)))
	if latest, _ := d.Latest("a"); latest.ID != r.ID {
		t.Fatal("replayed on restart")
	}
	for _, owner := range []string{"a", "b"} {
		facts, err := memory.Recall(d.db, owner, "喜欢什么咖啡")
		must(t, err)
		if (len(facts) == 1) != (owner == "a") {
			t.Fatal(owner, facts)
		}
	}
	must(t, d.Remove("a", src.ID, true))
	if facts, err := memory.Recall(d.db, "a", "咖啡"); err != nil || len(facts) != 0 {
		t.Fatal("stale recall")
	}
	must(t, d.Tick(night.Add(24*time.Hour)))
	if next := ready(t, d); next.ID == r.ID || next.Status != "succeeded" {
		t.Fatal(next)
	}
}

func TestDreamCategoriesAndBudget(t *testing.T) {
	d, stop := openService(t, filepath.Join(t.TempDir(), "caps.sqlite"), nil)
	defer stop()
	p := policy(t, d)
	p.Weekly = 2
	p, err := d.Configure("a", p)
	must(t, err)
	must(t, d.Tick(night))
	if r, _ := d.Latest("a"); r != nil {
		t.Fatal("empty work started")
	}
	for _, category := range []string{"memory", "reflection", "research"} {
		enqueue(t, d, category)
		must(t, d.Tick(night))
		r := ready(t, d)
		if r.Category != category || (category == "research" && r.Reason != "weekly") || (category != "research" && r.Status != "succeeded") {
			t.Fatal(r)
		}
	}
	pending, err := d.Memory.Sources("a", "")
	must(t, err)
	if len(pending) != 1 || pending[0].State != "queued" {
		t.Fatal(pending)
	}
	p.Weekly = 4
	_, err = d.Configure("a", p)
	must(t, err)
	must(t, d.Tick(night.Add(24*time.Hour)))
	if r := ready(t, d); r.Status != "succeeded" || r.Category != "research" {
		t.Fatal(r)
	}
	_, err = d.Start("a", Job{RequestID: "dream-20261220-memory", Category: "memory", Note: "bad", Version: 2})
	if !errors.Is(err, budget.Invalid) {
		t.Fatal(err)
	}
}

type slow struct {
	started chan struct{}
	release chan struct{}
}

func (p slow) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	close(p.started)
	<-p.release
	_ = emit("late draft")
	return harness.Response{}, nil
}
func TestRevocationSuppressesLateResult(t *testing.T) {
	for _, method := range []string{"pause", "remove", "revoke"} {
		t.Run(method, func(t *testing.T) {
			provider := slow{make(chan struct{}), make(chan struct{})}
			d, stop := openService(t, filepath.Join(t.TempDir(), "slow.sqlite"), provider)
			defer stop()
			defer func() {
				select {
				case <-provider.release:
				default:
					close(provider.release)
				}
			}()
			p, err := d.Configure("a", policy(t, d))
			must(t, err)
			source := enqueue(t, d, "memory")
			must(t, d.Tick(night))
			select {
			case <-provider.started:
			case <-time.After(2 * time.Second):
				t.Fatal("not started")
			}
			switch method {
			case "pause":
				p.Paused = true
				_, err = d.Configure("a", p)
			case "remove":
				err = d.Remove("a", source.ID, true)
			case "revoke":
				_, err = d.db.Exec("UPDATE devices SET revoked=1 WHERE id='a'")
			}
			must(t, err)
			close(provider.release)
			if r := ready(t, d); r.Status != "cancelled" {
				t.Fatal(r)
			}
			if entries, err := d.Memory.List("a", ""); err != nil || len(entries) != 0 {
				t.Fatal("wrote after cancellation")
			}
		})
	}
}
