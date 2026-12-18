package scheduler

import (
	"path/filepath"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/storage"
)

func TestDreamingDollarLedgerAndReportUseActualRoute(t *testing.T) {
	for _, tc := range []struct {
		model string
		cost  int64
	}{
		{budget.GPTNano, 80}, {budget.GPTMini, 1013}, {budget.GeminiLite, 338},
	} {
		t.Run(tc.model, func(t *testing.T) {
			db, err := storage.Open(filepath.Join(t.TempDir(), "scheduled.sqlite"))
			must(t, err)
			t.Cleanup(func() { db.DB.Close() })
			_, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01')")
			must(t, err)
			m := &meter{receipt: harness.Usage{InputTokens: 600, OutputTokens: 125}}
			limits := budget.HostLimits{USDModels: tc.model, DailyCents: 50, MonthlyCents: 200}
			d, err := NewConfigured(db.DB, m, []string{Extractive}, limits, nil)
			must(t, err)
			t.Cleanup(d.Close)
			d.now = func() time.Time { return night }
			d.Ledger, err = budget.OpenLimited(db.DB, d.now, d.Ledger.Models(), limits)
			must(t, err)
			p := policy(t, d)
			p.USDPriceID, p.DailyCents, p.MonthlyCents = budget.USDPriceID, 50, 200
			p.Routes["memory"] = budget.Route{Limit: 6, Model: tc.model}
			_, err = d.Configure("a", p)
			must(t, err)
			enqueue(t, d, "memory")
			must(t, d.Tick(night))
			r := ready(t, d)
			if r.Status != "succeeded" || len(m.paid) != 1 || m.paid[0].Model != tc.model || len(m.local) != 0 {
				t.Fatal(r)
			}
			report, err := d.Report("a")
			must(t, err)
			if report.Days[0].USDMicro != tc.cost || report.Days[0].Micro != 0 || report.Days[0].Memory != 1 {
				t.Fatal(report.Days[0])
			}
			u, err := d.Ledger.Usage("a")
			must(t, err)
			if u.USDMonth != tc.cost || u.MonthMicro != 0 || u.USDUnknown != 0 {
				t.Fatal(u)
			}
		})
	}
}

func TestDollarHoldWaitsForNextWindowWithoutDoubleDispatch(t *testing.T) {
	db, err := storage.Open(filepath.Join(t.TempDir(), "scheduled.sqlite"))
	must(t, err)
	t.Cleanup(func() { db.DB.Close() })
	_, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01')")
	must(t, err)
	m := &meter{receipt: harness.Usage{InputTokens: 400000, OutputTokens: 1024}}
	limits := budget.HostLimits{USDModels: budget.GPTNano, DailyCents: 4, MonthlyCents: 6}
	d, err := NewConfigured(db.DB, m, []string{Extractive}, limits, nil)
	must(t, err)
	t.Cleanup(d.Close)
	now := night
	d.now = func() time.Time { return now }
	d.Ledger, err = budget.OpenLimited(db.DB, d.now, d.Ledger.Models(), limits)
	must(t, err)
	p := policy(t, d)
	p.USDPriceID, p.DailyCents, p.MonthlyCents = budget.USDPriceID, 3, 5
	p.Routes["memory"] = budget.Route{Limit: 6, Model: budget.GPTNano}
	p, err = d.Configure("a", p)
	must(t, err)
	enqueue(t, d, "memory")
	must(t, d.Tick(now))
	if r := ready(t, d); r.Status != "succeeded" {
		t.Fatal(r)
	}
	enqueue(t, d, "memory")
	_, err = d.Advance("a", Advance{Request: storage.ID(), Category: "memory", Version: p.Version})
	must(t, err)
	if r := ready(t, d); r.Status != "blocked" || r.Reason != "usd_cost_daily" {
		t.Fatal(r)
	}
	report, err := d.Report("a")
	must(t, err)
	if report.Queue["memory"] != 1 || report.Days[0].Total != 1 || len(m.paid) != 1 {
		t.Fatal(report)
	}
	d.mu.Lock()
	now = now.Add(24 * time.Hour)
	d.mu.Unlock()
	must(t, d.Tick(now))
	if r := ready(t, d); r.Status != "succeeded" {
		t.Fatal(r)
	}
	report, err = d.Report("a")
	must(t, err)
	if report.Queue["memory"] != 0 || report.Days[0].Total != 1 || len(m.paid) != 2 {
		t.Fatal(report)
	}
	for _, reason := range []budget.Limit{"usd_host_daily", "usd_host_monthly", "usd_cost_daily", "usd_cost_monthly"} {
		if code, retry := goalFailure(reason); !retry || code != string(reason) {
			t.Fatal(code, retry)
		}
	}
	for _, reason := range []budget.Limit{"private_input", "price_expired", "cost_unknown"} {
		if _, retry := goalFailure(reason); retry {
			t.Fatal("unsafe automatic retry", reason)
		}
	}
}
