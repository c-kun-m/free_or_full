package budget

import (
	"fmt"
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/storage"
)

func currencies(t *testing.T) (*Ledger, *time.Time) {
	t.Helper()
	cny, clock := paid(t, HostLimits{DailyFen: 500, MonthlyFen: 1000})
	limits := HostLimits{DailyFen: 500, MonthlyFen: 1000, USDModels: GPTNano + "," + GPTMini + "," + GeminiLite, DailyCents: 37, MonthlyCents: 55, Library: true}
	l, err := OpenLimited(cny.db, cny.now, append(cny.Models(), limits.USDModelIDs()...), limits)
	if err != nil {
		t.Fatal(err)
	}
	return l, clock
}
func usdGrant(t *testing.T, l *Ledger, owner, model string) Request {
	t.Helper()
	p, _ := l.Preset("deep")
	p.USDPriceID, p.DailyCents, p.MonthlyCents = USDPriceID, 37, 55
	p.Routes["memory"] = Route{10, model}
	p, err := l.Save(owner, p)
	if err != nil {
		t.Fatal(err)
	}
	return Request{Owner: owner, Run: storage.ID(), ID: storage.ID(), Lane: "memory", Version: p.Version, Model: model}
}

func TestUSDConsentAndRates(t *testing.T) {
	l, at := currencies(t)
	s := l.USD()
	if s == nil || !s.Active || s.ID != USDPriceID || len(s.Prices) != 3 || s.Prices[0].ReserveMicro != 20410 || s.Prices[1].ReserveMicro != 304608 || s.Prices[2].ReserveMicro != 360448 {
		t.Fatal(s)
	}
	for _, name := range []string{"off", "light", "standard", "deep"} {
		p, err := l.Preset(name)
		if err != nil || p.USDPriceID != "" || p.MonthlyCents != 0 {
			t.Fatal(p, err)
		}
		for _, r := range p.Routes {
			if PaidModel(r.Model) {
				t.Fatal("preset picked cloud")
			}
		}
	}
	for _, limits := range []HostLimits{
		{USDModels: GeminiLite, DailyCents: 36, MonthlyCents: 100},
		{USDModels: GPTMini, DailyCents: 31},
		{USDModels: GPTNano, DailyCents: 3, MonthlyCents: 2},
		{USDModels: "openai/gpt-5-nano", DailyCents: 500, MonthlyCents: 500},
		{USDModels: GPTNano + "," + GPTNano, DailyCents: 500, MonthlyCents: 500},
		{USDModels: Flash, DailyCents: 500, MonthlyCents: 500},
		{DailyCents: 37, MonthlyCents: 50},
	} {
		if limits.Valid() {
			t.Fatal(limits)
		}
	}
	if _, err := OpenLimited(l.db, l.now, []string{Economy, GPTNano}, HostLimits{}); err != Invalid {
		t.Fatal("host opt-in missing")
	}
	p, _ := l.Preset("standard")
	p.Routes["memory"] = Route{4, GPTNano}
	for _, x := range []struct {
		price      string
		day, month int64
	}{{"", 0, 0}, {"old", 3, 4}, {USDPriceID, 3, 2}, {USDPriceID, 2, 4}, {USDPriceID, 38, 38}, {USDPriceID, 3, 56}} {
		p.USDPriceID, p.DailyCents, p.MonthlyCents = x.price, x.day, x.month
		if _, err := l.Save("a", p); err != Invalid {
			t.Fatal("invalid policy admitted", x, err)
		}
	}
	p.DailyCents, p.MonthlyCents = 3, 4
	p.DreamEnabled, p.CollectChats = true, true
	if _, err := l.Save("a", p); err != Invalid {
		t.Fatal("chats authorized implicitly")
	}
	p.CloudChats = true
	p.LibraryDaily = 1
	p.Routes["research"] = Route{1, GPTNano}
	if _, err := l.Save("a", p); err != Invalid {
		t.Fatal("library egress")
	}
	p.LibraryDaily = 0
	if _, err := l.Save("a", p); err != nil {
		t.Fatal(err)
	}
	r := usdGrant(t, l, "b", GPTMini)
	if _, err := l.Reserve(r); err != nil {
		t.Fatal(err)
	}
	*at = validUntil
	if l.USD().Active {
		t.Fatal("stale price")
	}
	r.ID, r.Run = storage.ID(), storage.ID()
	if _, err := l.Reserve(r); err != Limit("price_expired") {
		t.Fatal(err)
	}
}
func TestSeparateCurrenciesIdempotentReceiptAndCatalogChange(t *testing.T) {
	l, _ := currencies(t)
	p, _ := l.Preset("standard")
	p.PriceID, p.DailyFen, p.MonthlyFen = PriceID, 300, 900
	p.USDPriceID, p.DailyCents, p.MonthlyCents = USDPriceID, 37, 55
	p.Routes["memory"] = Route{4, Flash}
	p.Routes["reflection"] = Route{4, GPTNano}
	p, err := l.Save("a", p)
	if err != nil {
		t.Fatal(err)
	}
	c := Request{Owner: "a", Run: "first", ID: "CNY", Lane: "memory", Model: Flash, Version: p.Version}
	d := Request{Owner: "a", Run: "second", ID: "USD", Lane: "reflection", Model: GPTNano, Version: p.Version}
	for _, r := range []Request{c, d} {
		if _, err = l.Reserve(r); err != nil {
			t.Fatal(err)
		}
	}
	u, err := l.Usage("a")
	if err != nil || u.Today != 2 || u.HeldMicro != reserveMicro || u.USDHeld != 20410 {
		t.Fatal(u, err)
	}
	if l.Settle(d, time.Second) != Invalid {
		t.Fatal("unmetered settlement")
	}
	if l.SettlePaid(c, time.Second, 3, 2) != nil || l.SettlePaid(d, time.Second, 0, 0) != Limit("cost_unknown") {
		t.Fatal("settlement")
	}
	u, err = l.Usage("a")
	if err != nil || u.MonthMicro != 22 || u.USDUnknown != 20410 || u.UnknownMicro != 0 || u.USDMonth != 20410 {
		t.Fatal(u, err)
	}
	for range 2 {
		if err = l.SettlePaid(d, time.Second, 5, 2); err != nil {
			t.Fatal(err)
		}
	}
	if l.SettlePaid(d, time.Second, 3, 2) != Conflict {
		t.Fatal("replacement receipt")
	}
	u, err = l.Usage("a")
	if err != nil || u.MonthMicro != 22 || u.USDMonth != 2 || u.USDToday != 2 || u.USDUnknown != 0 || u.USDInput != 5 || u.USDOutput != 2 {
		t.Fatal(u, err)
	}
	off, err := OpenFor(l.db, l.now, []string{"builtin/extractive"})
	if err != nil {
		t.Fatal(err)
	}
	old, err := off.Policy("a")
	if err != nil || old.Enabled || old.Version != p.Version+1 || old.USDPriceID != "" {
		t.Fatal(old, err)
	}
	u, err = off.Usage("a")
	if err != nil || u.USDMonth != 2 || u.MonthMicro != 22 {
		t.Fatal("historical amounts lost")
	}
}
func TestUSDLastHostSlotAndRestart(t *testing.T) {
	l, at := currencies(t)
	a, b := usdGrant(t, l, "a", GeminiLite), usdGrant(t, l, "b", GeminiLite)
	results := make(chan error, 20)
	var wg sync.WaitGroup
	for i := range 20 {
		req := a
		if i%2 != 0 {
			req = b
		}
		req.ID, req.Run = fmt.Sprint("req", i), fmt.Sprint("run", i)
		wg.Add(1)
		go func() { defer wg.Done(); _, err := l.Reserve(req); results <- err }()
	}
	wg.Wait()
	close(results)
	success := 0
	for err := range results {
		switch err {
		case nil:
			success++
		case Limit("usd_cost_daily"), Limit("usd_host_daily"):
		default:
			t.Fatal(err)
		}
	}
	if success != 1 {
		t.Fatal(success)
	}
	owner, err := OpenLimited(l.db, l.now, l.Models(), l.Host())
	if err != nil {
		t.Fatal(err)
	}
	ua, _ := owner.Usage("a")
	ub, _ := owner.Usage("b")
	if ua.USDUnknown+ub.USDUnknown != 360448 || ua.Today+ub.Today != 1 {
		t.Fatal(ua, ub)
	}
	*at = at.Add(24 * time.Hour)
	if _, err = owner.Reserve(a); err != Limit("usd_cost_monthly") && err != Limit("usd_host_monthly") {
		t.Fatal(err)
	}
	*at = at.Add(24 * time.Hour)
	if _, err = owner.Reserve(b); err != nil {
		t.Fatal(err)
	}
}
