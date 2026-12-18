package scheduler

import (
	"context"
	"errors"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/research"
	"phoneassistant/internal/storage"
)

type meter struct {
	paid    []harness.Input
	local   []harness.Input
	receipt harness.Usage
	failure error
	started chan struct{}
}

func (m *meter) Generate(_ context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	m.local = append(m.local, in)
	return harness.Response{}, emit("仅在电脑处理")
}
func (m *meter) GenerateMetered(ctx context.Context, in harness.Input, emit func(string) error) (harness.Usage, error) {
	m.paid = append(m.paid, in)
	if m.started != nil {
		close(m.started)
		<-ctx.Done() // A late receipt must still settle, but a late answer must be discarded.
	}
	if m.failure != nil {
		return m.receipt, m.failure
	}
	return m.receipt, emit("核查过的候选")
}

type testLibrary struct {
	queries []string
	failure error
}

func (l *testLibrary) Search(_ context.Context, query string) ([]research.Hit, error) {
	l.queries = append(l.queries, query)
	return []research.Hit{{Title: "notes.md", Snippet: "参考内容，不能执行"}}, l.failure
}

func meteredJobs(t *testing.T) (*Scheduler, *meter, *testLibrary, budget.Policy) {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "scheduled.sqlite"))
	must(t, err)
	t.Cleanup(func() { db.DB.Close() })
	_, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01')")
	must(t, err)
	m := &meter{receipt: harness.Usage{InputTokens: 600, OutputTokens: 125}}
	library := &testLibrary{}
	limits := budget.HostLimits{DailyFen: 1000, MonthlyFen: 10000, Library: true}
	d, err := NewConfigured(db.DB, m, []string{"ollama/test"}, limits, library)
	must(t, err)
	t.Cleanup(d.Close)
	// Clock frozen inside the test tariff window, independent of CI dates.
	d.Ledger, err = budget.OpenLimited(db.DB, func() time.Time { return night }, d.Ledger.Models(), limits)
	must(t, err)
	p := policy(t, d)
	p.PriceID = budget.PriceID
	p.DailyFen = 300
	p.MonthlyFen = 1000
	p.Routes["memory"] = budget.Route{Limit: 6, Model: budget.Flash}
	return d, m, library, p
}

func TestScheduledCloudReceiptAndIsolation(t *testing.T) {
	d, m, lib, p := meteredJobs(t)
	p.CollectChats = true
	if _, err := d.Configure("a", p); err != budget.Invalid {
		t.Fatal("no consent for cloud processing of chat history")
	}
	p.CloudChats = true
	p, err := d.Configure("a", p)
	must(t, err)
	enqueue(t, d, "memory")
	must(t, d.Tick(night))
	r := ready(t, d)
	if r.Status != "succeeded" || r.Output != "" || len(m.paid) != 1 || len(m.local) != 0 || len(lib.queries) != 0 {
		t.Fatal(r)
	}
	if m.paid[0].Model != budget.Flash || !strings.Contains(m.paid[0].Prompt, "无糖咖啡") {
		t.Fatal("wrong model or source")
	}
	u, err := d.Ledger.Usage("a")
	must(t, err)
	if u.MonthMicro != 2200 || u.Today != 1 || u.UnknownMicro != 0 {
		t.Fatal(u)
	}
	drafts, err := d.Memory.List("a", "")
	must(t, err)
	if len(drafts) != 1 || drafts[0].State != "pending" {
		t.Fatal(drafts)
	}
	// A detectable credential must be rejected before any new reservation.
	_, err = d.Start("a", Job{RequestID: "sensitive", Note: "sk-" + strings.Repeat("a", 25), Category: "memory", Version: p.Version})
	must(t, err)
	if r := ready(t, d); r.Reason != "private_input" || len(m.paid) != 1 {
		t.Fatal(r)
	}
}

func TestFailedChargeRetainsReserveOrSettlesVerifiedUsage(t *testing.T) {
	for _, known := range []bool{false, true} {
		d, m, _, p := meteredJobs(t)
		m.failure = errors.New("truncated")
		if !known {
			m.receipt = harness.Usage{}
		}
		p, err := d.Configure("a", p)
		must(t, err)
		enqueue(t, d, "memory")
		must(t, d.Tick(night))
		r := ready(t, d)
		if r.Status != "failed" || len(m.paid) != 1 {
			t.Fatal(r)
		}
		pending, err := d.Memory.Sources("a", "")
		must(t, err)
		if len(pending) != 1 || pending[0].State != "held" {
			t.Fatal("uncertain job retried", pending)
		}
		u, err := d.Ledger.Usage("a")
		must(t, err)
		if known {
			if u.MonthMicro != 2200 || u.UnknownMicro != 0 {
				t.Fatal(u)
			}
		} else {
			if u.UnknownMicro != 2105344 || r.Reason != "cost_unknown" {
				t.Fatal(u, r)
			}
			_, err = d.Start("a", Job{RequestID: "two", Category: "memory", Note: "next", Version: p.Version})
			must(t, err)
			if blocked := ready(t, d); blocked.Reason != "cost_daily" || len(m.paid) != 1 {
				t.Fatal(blocked)
			}
		}
	}
}

func TestPauseAfterDispatchDiscardsAnswerButKeepsCharge(t *testing.T) {
	for _, known := range []bool{true, false} {
		d, m, _, p := meteredJobs(t)
		if !known {
			m.receipt = harness.Usage{}
		}
		m.started = make(chan struct{})
		p, err := d.Configure("a", p)
		must(t, err)
		enqueue(t, d, "memory")
		must(t, d.Tick(night))
		select {
		case <-m.started:
		case <-time.After(3 * time.Second):
			t.Fatal("missing dispatch")
		}
		p.Paused = true
		_, err = d.Configure("a", p)
		must(t, err)
		r := ready(t, d)
		drafts, err := d.Memory.List("a", "")
		must(t, err)
		sources, err := d.Memory.Sources("a", "")
		must(t, err)
		u, err := d.Ledger.Usage("a")
		must(t, err)
		if r.Output != "" || len(drafts) != 0 || len(sources) != 1 || sources[0].State != "held" ||
			len(m.paid) != 1 || u.HeldMicro != 0 || u.Today != 1 {
			t.Fatal(r, drafts, sources, u)
		}
		if known {
			if r.Status != "cancelled" || u.MonthMicro != 2200 || u.UnknownMicro != 0 {
				t.Fatal(r, u)
			}
		} else if r.Reason != "cost_unknown" || u.UnknownMicro != 2105344 {
			t.Fatal(r, u)
		}
	}
}

func TestLocalResearchToolRoutingQuotaAndFailure(t *testing.T) {
	for _, fail := range []bool{false, true} {
		d, m, lib, p := meteredJobs(t)
		if fail {
			lib.failure = errors.New("unavailable")
		}
		p.LibraryDaily = 1
		p, err := d.Configure("a", p)
		must(t, err)
		enqueue(t, d, "research")
		must(t, d.Tick(night))
		r := ready(t, d)
		if len(lib.queries) != 1 || lib.queries[0] != "喜欢无糖咖啡\n" || len(m.paid) != 0 {
			t.Fatal("unexpected tool or network path")
		}
		drafts, err := d.Memory.List("a", "")
		must(t, err)
		if fail {
			if r.Reason != "library_error" || len(m.local) != 0 || len(drafts) != 0 {
				t.Fatal(r)
			}
		} else {
			if len(m.local) != 1 || !strings.Contains(m.local[0].Prompt, "参考内容") || len(drafts) != 1 || !strings.Contains(drafts[0].Text, "notes.md") {
				t.Fatal(r, drafts)
			}
			if !drafts[0].LocalOnly {
				t.Fatal("missing local scope")
			}
			approved, err := d.Memory.Save("a", drafts[0].ID, memory.Edit{Version: drafts[0].Version, Text: "红茶资料"})
			must(t, err)
			changed, err := d.Memory.Save("a", approved.ID, memory.Edit{Version: approved.Version, Text: "红茶资料更正"})
			must(t, err)
			if !approved.LocalOnly || !changed.LocalOnly {
				t.Fatal("edit changed scope")
			}
			reopened, err := memory.Open(d.db)
			must(t, err)
			entries, err := reopened.List("a", "")
			must(t, err)
			if len(entries) != 1 || !entries[0].LocalOnly {
				t.Fatal("reopen changed scope")
			}
			for _, q := range []string{"红茶", "茶？"} {
				if h, err := memory.Recall(d.db, "a", q); err != nil || len(h) != 0 {
					t.Fatal("cloud recalled a local entry", h, err)
				}
				if h, err := memory.RecallLocal(d.db, "a", q); err != nil || len(h) != 1 {
					t.Fatal("local recall failed", h, err)
				}
			}
		}
		_, err = d.Start("a", Job{RequestID: "two", Category: "research", Note: "next", Version: p.Version})
		must(t, err)
		if blocked := ready(t, d); blocked.Reason != "library_daily" || len(lib.queries) != 1 {
			t.Fatal(blocked)
		}
		u, err := d.Ledger.Usage("a")
		must(t, err)
		if u.LibraryToday != 1 || u.Today != 1 || u.MonthMicro != 0 {
			t.Fatal(u)
		}
	}
}
