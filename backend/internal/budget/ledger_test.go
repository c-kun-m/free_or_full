package budget

import (
	"errors"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/storage"
)

func fixture(t *testing.T) (*Ledger, *time.Time) {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "quota.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01'),('b','b',x'02')"); err != nil {
		t.Fatal(err)
	}
	at := time.Date(2026, 12, 19, 12, 0, 0, 0, time.UTC)
	ledger, err := Open(db.DB, func() time.Time { return at })
	if err != nil {
		t.Fatal(err)
	}
	return ledger, &at
}

func request() Request {
	return Request{Owner: "a", ID: storage.ID(), Run: "one", Lane: "memory", Model: Economy, Version: 1}
}

func TestPolicyDefaultsVersionsAndIsolation(t *testing.T) {
	ledger, _ := fixture(t)
	if _, err := ledger.Reserve(request()); err != Limit("disabled") {
		t.Fatal(err)
	}
	for _, name := range []string{"off", "light", "standard", "deep"} {
		p, err := Preset(name)
		if err != nil || p.validate() != nil {
			t.Fatal(name)
		}
	}
	p, _ := Preset("standard")
	if _, err := ledger.Save("a", p); err != nil {
		t.Fatal(err)
	}
	if _, err := ledger.Save("a", p); !errors.Is(err, Conflict) {
		t.Fatal("accepted stale policy")
	}
	if _, err := ledger.Save("b", p); err != nil {
		t.Fatal(err)
	}
	if _, err := ledger.Reserve(request()); err != nil {
		t.Fatal(err)
	}
	usage, err := ledger.Usage("b")
	if err != nil || usage.Today != 0 {
		t.Fatal(usage, err)
	}
	p.Routes["memory"] = Route{13, Research}
	if _, err = ledger.Save("a", p); err != Invalid {
		t.Fatal(err)
	}
}

func TestLastSlotIsAtomic(t *testing.T) {
	ledger, _ := fixture(t)
	p, _ := Preset("light")
	p.Daily = 1
	p.Routes["memory"] = Route{1, Economy}
	p.Routes["reflection"] = Route{0, Economy}
	if _, err := ledger.Save("a", p); err != nil {
		t.Fatal(err)
	}
	var wg sync.WaitGroup
	for range 16 {
		wg.Go(func() {
			if _, err := ledger.Reserve(request()); err != nil && err != Limit("daily") {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	usage, err := ledger.Usage("a")
	if err != nil || usage.Today != 1 || usage.Held != 1 {
		t.Fatal(usage, err)
	}
	t.Logf(`PA_EVAL {"id":"S03","stage":"race","contenders":16,"reserved":%d,"held":%d}`, usage.Today, usage.Held)
}

func TestUnknownRetainsSlotAndSettlesOnce(t *testing.T) {
	ledger, _ := fixture(t)
	p, _ := Preset("standard")
	if _, err := ledger.Save("a", p); err != nil {
		t.Fatal(err)
	}
	r := request()
	if _, err := ledger.Reserve(r); err != nil {
		t.Fatal(err)
	}
	next, err := Open(ledger.db, ledger.now)
	if err != nil {
		t.Fatal(err)
	}
	u, err := next.Usage("a")
	if err != nil || u.Today != 1 || u.Unknown != 1 || u.Held != 0 {
		t.Fatal(u, err)
	}
	for _, elapsed := range []time.Duration{2 * time.Second, 4 * time.Second} {
		if err = next.Settle(r, elapsed); err != nil {
			t.Fatal(err)
		}
	}
	u, err = next.Usage("a")
	if err != nil || u.Today != 1 || u.Unknown != 0 || u.Elapsed != 2000 {
		t.Fatal(u, err)
	}
	if _, err = next.Reserve(r); !errors.Is(err, Conflict) {
		t.Fatal(err)
	}
}

func TestDayWeekAndRunWindows(t *testing.T) {
	ledger, at := fixture(t)
	p, _ := Preset("light")
	p.Weekly = 1
	if _, err := ledger.Save("a", p); err != nil {
		t.Fatal(err)
	}
	r := request()
	if _, err := ledger.Reserve(r); err != nil {
		t.Fatal(err)
	}
	*at = at.Add(4 * time.Hour) // Sunday midnight in Shanghai
	u, err := ledger.Usage("a")
	if err != nil || u.Today != 0 || u.Week != 1 {
		t.Fatal(u, err)
	}
	if _, err = ledger.Reserve(request()); err != Limit("weekly") {
		t.Fatal(err)
	}
	*at = at.Add(24 * time.Hour)
	if _, err = ledger.Reserve(request()); err != Limit("per_run") {
		t.Fatal(err)
	}
	r = request()
	r.Run = "new-task"
	if _, err = ledger.Reserve(r); err != nil {
		t.Fatal(err)
	}
}

func TestRouteCapsAndTime(t *testing.T) {
	ledger, _ := fixture(t)
	p, _ := Preset("standard")
	p.ModelLimits[Economy] = 1
	p.Routes["memory"] = Route{1, Economy}
	p.DailySeconds = 3
	p.RunSeconds = 2
	if _, err := ledger.Save("a", p); err != nil {
		t.Fatal(err)
	}
	one := request()
	if d, err := ledger.Reserve(one); err != nil || d != 2*time.Second {
		t.Fatal(d, err)
	}
	if err := ledger.Settle(one, 2*time.Second); err != nil {
		t.Fatal(err)
	}
	r := request()
	if _, err := ledger.Reserve(r); err != Limit("category") {
		t.Fatal(err)
	}
	r.Lane = "reflection"
	if _, err := ledger.Reserve(r); err != Limit("model") {
		t.Fatal(err)
	}
	r.Run = "two"
	r.Lane = "research"
	if _, err := ledger.Reserve(r); err != Conflict {
		t.Fatal(err)
	}
	r.Model = Research
	if d, err := ledger.Reserve(r); err != nil || d != time.Second {
		t.Fatal(d, err)
	}
	r.ID = storage.ID()
	if _, err := ledger.Reserve(r); err != Limit("time") {
		t.Fatal(err)
	}
}
