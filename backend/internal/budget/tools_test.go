package budget

import (
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/storage"
)

func TestToolsNeedDestinationAndBothCaps(t *testing.T) {
	l, at := fixture(t)
	host := HostLimits{ToolCaps: ToolCaps{WebProvider: "wikipedia-zh", WebDaily: 1, CodexModel: "contract-test", CodexDaily: 2}}
	l.host = host
	p, _ := Preset("deep")
	for _, bad := range []ToolCaps{
		{WebProvider: "wikipedia-zh"}, {WebDaily: 1}, {WebProvider: "wikipedia-zh", WebDaily: 2},
		{CodexDaily: 1, CodexModel: "different"}, {WebProvider: "wikipedia-en", WebDaily: 1},
		{WebProvider: "searxng:private.test/path", WebDaily: 1},
	} {
		p.ToolCaps = bad
		if _, err := l.Save("a", p); err != Invalid {
			t.Fatal("accepted wrong scope", bad, err)
		}
	}
	p.ToolCaps = host.ToolCaps
	p.CodexDaily = 1
	for _, o := range []string{"a", "b"} {
		if _, err := l.Save(o, p); err != nil {
			t.Fatal(err)
		}
	}
	r := request()
	r.Model = p.Target("web")
	if _, err := l.Reserve(r); err != Conflict {
		t.Fatal("wrong lane", err)
	}
	r.Lane = "research"
	var wg sync.WaitGroup
	outcomes := make(chan error, 20)
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			v := r
			if i%2 == 1 {
				v.Owner = "b"
			}
			v.Run = storage.ID()
			v.ID = storage.ID()
			_, err := l.Reserve(v)
			if err == nil {
				err = l.Settle(v, time.Millisecond)
			}
			outcomes <- err
		}(i)
	}
	wg.Wait()
	close(outcomes)
	ok := 0
	for e := range outcomes {
		switch e {
		case nil:
			ok++
		case Limit("web_daily"), Limit("host_web_daily"):
		default:
			t.Fatal(e)
		}
	}
	if ok != 1 {
		t.Fatal(ok)
	}
	r.Model = p.Target("codex")
	if _, err := l.Reserve(r); err != nil {
		t.Fatal(err)
	}
	r.ID = storage.ID()
	r.Run = storage.ID()
	if _, err := l.Reserve(r); err != Limit("codex_daily") {
		t.Fatal(err)
	}
	u, err := l.Usage("a")
	if err != nil || u.Today != u.WebToday+1 || u.CodexToday != 1 || u.MonthMicro != 0 || u.Held != 1 {
		t.Fatal(u, err)
	}
	*at = at.Add(24 * time.Hour)
	r.Run = storage.ID()
	if _, err := l.Reserve(r); err != nil {
		t.Fatal(err)
	}
	if err := l.Release(r); err != nil {
		t.Fatal(err)
	}
	u, _ = l.Usage("a")
	if u.WebToday+u.CodexToday != 0 {
		t.Fatal(u)
	}
	host.CodexModel = "another"
	fresh, err := OpenLimited(l.db, l.now, l.models, host)
	if err != nil {
		t.Fatal(err)
	}
	next, err := fresh.Policy("a")
	if err != nil || next.Enabled || next.Version != 2 {
		t.Fatal(next, err)
	}
}
