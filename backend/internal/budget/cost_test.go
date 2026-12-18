package budget

import (
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/storage"
)

func paid(t testing.TB, host HostLimits) (*Ledger, *time.Time) {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "charges.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01'),('b','b',x'02')"); err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 30, 12, 0, 0, 0, shanghai)
	l, err := OpenLimited(db.DB, func() time.Time { return now }, []string{"builtin/extractive", Flash}, host)
	if err != nil {
		t.Fatal(err)
	}
	return l, &now
}
func authorize(t testing.TB, l *Ledger, owner string, day, month int64) Request {
	t.Helper()
	p, err := l.Preset("standard")
	if err != nil {
		t.Fatal(err)
	}
	for _, r := range p.Routes {
		if r.Model == Flash {
			t.Fatal("preset chose a paid model")
		}
	}
	p.DailyFen = day
	p.MonthlyFen = month
	p.PriceID = PriceID
	p.Routes["memory"] = Route{Limit: 6, Model: Flash}
	p, err = l.Save(owner, p)
	if err != nil {
		t.Fatal(err)
	}
	return Request{Owner: owner, Run: "run", ID: storage.ID(), Lane: "memory", Model: Flash, Version: p.Version}
}

func TestCloudRequiresConsentAndCurrentPrice(t *testing.T) {
	l, at := paid(t, HostLimits{DailyFen: 500, MonthlyFen: 5000, Library: true})
	if l.Price() == nil || l.Price().ReserveMicro != 2105344 {
		t.Fatal(l.Price())
	}
	p, _ := l.Preset("standard")
	p.Routes["memory"] = Route{Limit: 2, Model: Flash}
	for _, price := range []string{"", "old", PriceID} {
		p.PriceID = price
		p.DailyFen = 210
		p.MonthlyFen = 300
		if _, err := l.Save("a", p); !errors.Is(err, Invalid) {
			t.Fatal("accepted invalid budget", price, err)
		}
	}
	p.DailyFen = 300
	p.LibraryDaily = 1
	p.Routes["research"] = Route{Limit: 1, Model: Flash}
	if _, err := l.Save("a", p); !errors.Is(err, Invalid) {
		t.Fatal("allowed sending local files")
	}
	r := authorize(t, l, "a", 300, 400)
	*at = validUntil
	if _, err := l.Reserve(r); err != Limit("price_expired") {
		t.Fatal(err)
	}
	u, err := l.Usage("a")
	if err != nil || u.Today != 0 || u.MonthMicro != 0 {
		t.Fatal(u, err)
	}
}

func TestSharedHostReservationRace(t *testing.T) {
	l, _ := paid(t, HostLimits{DailyFen: 300, MonthlyFen: 600})
	calls := []Request{authorize(t, l, "a", 300, 600), authorize(t, l, "b", 300, 600)}
	var wg sync.WaitGroup
	results := make(chan error, 2)
	for _, r := range calls {
		wg.Add(1)
		go func() { defer wg.Done(); _, err := l.Reserve(r); results <- err }()
	}
	wg.Wait()
	close(results)
	var ok, blocked int
	for err := range results {
		switch err {
		case nil:
			ok++
		case Limit("host_daily"):
			blocked++
		default:
			t.Fatal(err)
		}
	}
	if ok != 1 || blocked != 1 {
		t.Fatal(ok, blocked)
	}
	a, _ := l.Usage("a")
	b, _ := l.Usage("b")
	if a.Today+b.Today != 1 || a.MonthMicro+b.MonthMicro != reserveMicro || a.HeldMicro+b.HeldMicro != reserveMicro {
		t.Fatal(a, b)
	}
}

func TestReceiptsRestartAndMonthlyReset(t *testing.T) {
	l, at := paid(t, HostLimits{DailyFen: 800, MonthlyFen: 800})
	r := authorize(t, l, "a", 300, 300)
	if _, err := l.Reserve(r); err != nil {
		t.Fatal(err)
	}
	if err := l.Settle(r, time.Second); err != Invalid {
		t.Fatal("unpriced settlement accepted", err)
	}
	next, err := OpenLimited(l.db, l.now, l.models, l.host)
	if err != nil {
		t.Fatal(err)
	}
	u, err := next.Usage("a")
	if err != nil || u.UnknownMicro != reserveMicro || u.HeldMicro != 0 {
		t.Fatal(err, u)
	}
	if err := next.SettlePaid(r, time.Second, 0, 0); err != Limit("cost_unknown") {
		t.Fatal(err)
	}
	if err := next.SettlePaid(r, time.Second, 1<<40, 200); err != Limit("cost_unknown") {
		t.Fatal(err)
	}
	check := r
	check.ID = storage.ID()
	if _, err := next.Reserve(check); err != Limit("cost_daily") {
		t.Fatal(err)
	}
	*at = at.AddDate(0, 0, 1)
	if _, err := next.Reserve(check); err != Limit("cost_monthly") {
		t.Fatal(err)
	}
	for range 2 {
		if err := next.SettlePaid(r, 2*time.Second, 250, 32); err != nil {
			t.Fatal(err)
		}
	}
	if err := next.SettlePaid(r, time.Second, 100, 1); err != Conflict {
		t.Fatal("modified receipt", err)
	}
	u, err = next.Usage("a")
	if err != nil || u.MonthMicro != 756 || u.TodayMicro != 0 || u.MonthInput != 250 || u.MonthOutput != 32 || u.UnknownMicro != 0 {
		t.Fatal(err, u)
	}
	if _, err := next.Reserve(check); err != nil {
		t.Fatal(err)
	}
	*at = at.AddDate(0, 0, 1)
	if err = next.Check(check); err == nil {
		t.Fatal("stale prior-day permit")
	}
	u, err = next.Usage("a")
	if err != nil || u.MonthMicro != 0 || u.Week != 2 {
		t.Fatal(u, err)
	}
}
func TestUndispatchedReleaseAndRevoke(t *testing.T) {
	l, _ := paid(t, HostLimits{DailyFen: 500, MonthlyFen: 600})
	r := authorize(t, l, "a", 300, 400)
	if _, err := l.Reserve(r); err != nil {
		t.Fatal(err)
	}
	if err := l.Check(r); err != nil {
		t.Fatal(err)
	}
	if _, err := l.db.Exec("UPDATE devices SET revoked=1 WHERE id='a'"); err != nil {
		t.Fatal(err)
	}
	if err := l.Check(r); err != Conflict {
		t.Fatal(err)
	}
	if err := l.Release(r); err != nil {
		t.Fatal(err)
	}
	if u, err := l.Usage("a"); err != nil || u.Today != 0 || u.MonthMicro != 0 {
		t.Fatal(err, u)
	}
}

func TestWithdrawnHostAuthorizationCannotResurrect(t *testing.T) {
	l, _ := paid(t, HostLimits{DailyFen: 500, MonthlyFen: 600})
	authorize(t, l, "a", 300, 400)
	old, err := l.Policy("a")
	if err != nil {
		t.Fatal(err)
	}
	off, err := OpenFor(l.db, l.now, []string{"builtin/extractive"})
	if err != nil {
		t.Fatal(err)
	}
	p, err := off.Policy("a")
	if err != nil || p.Enabled {
		t.Fatal(p, err)
	}
	restored, err := OpenLimited(l.db, l.now, l.models, l.host)
	if err != nil {
		t.Fatal(err)
	}
	p, err = restored.Policy("a")
	if err != nil || p.Enabled || p.PriceID != "" {
		t.Fatal("re-enabling the host unexpectedly restored paid authorization", err)
	}
	if _, err = restored.Save("a", old); err != Conflict {
		t.Fatal("stale phone revived withdrawn authorization", err)
	}
}

func BenchmarkPaidLedger(b *testing.B) {
	l, at := paid(b, HostLimits{DailyFen: 5000, MonthlyFen: 50000})
	r := authorize(b, l, "a", 5000, 50000)
	p, _ := l.Policy("a")
	p.Daily = 10000
	p.Weekly = 70000
	p.DailySeconds = 86400
	p.Routes["memory"] = Route{Limit: 9990, Model: Flash}
	p.ModelLimits[Flash] = 10000
	p, err := l.Save("a", p)
	if err != nil {
		b.Fatal(err)
	}
	r.Version = p.Version
	b.ReportAllocs()
	b.ResetTimer()
	for i := 0; i < b.N; i++ {
		if i > 0 && i%9000 == 0 {
			*at = at.AddDate(0, 0, 1)
		}
		r.ID = fmt.Sprint(i)
		r.Run = r.ID
		if _, err := l.Reserve(r); err != nil {
			b.Fatal(err)
		}
		if err := l.Check(r); err != nil {
			b.Fatal(err)
		}
		if err := l.SettlePaid(r, time.Second, 500, 200); err != nil {
			b.Fatal(err)
		}
	}
}
