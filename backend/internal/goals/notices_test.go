package goals

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"
)

func noticeGoal(t testing.TB, s *Store, owner, id string, priority int, when time.Time) Goal {
	t.Helper()
	g, err := s.Create(owner, Input{Request: id, Title: "Result " + id, Priority: priority, Days: 14, Method: Web, Questions: []string{"private-query"}}, when)
	if err != nil {
		t.Fatal(err)
	}
	g, err = s.Mutate(owner, g.ID, when, func(g *Goal) error {
		if e := g.Begin("job-"+id, "", "test", g.Version, 1, when); e != nil {
			return e
		}
		return g.Finish("job-"+id, "private-answer", []Reference{{Title: "private-source", URL: "https://example.com"}}, "", false, when)
	})
	if err != nil {
		t.Fatal(err)
	}
	return g
}

func TestRecentResultsHighPrioritySurvivesMoreThan128Completions(t *testing.T) {
	s, _, now := goalDB(t)
	first := noticeGoal(t, s, "a", "first", 2, now.Add(-24*time.Hour))
	for i := range 135 {
		noticeGoal(t, s, "a", fmt.Sprintf("low-%03d", i), 0, now.Add(-time.Duration(i)*time.Second))
	}
	rows, err := s.RecentResults(context.Background(), "a", now)
	if err != nil || len(rows) != 24 || rows[0].ID != first.ID || rows[1].Title != "Result low-000" {
		t.Fatalf("priority or result cap not honored, n=%d err=%v", len(rows), err)
	}
}

func BenchmarkRecentResults(b *testing.B) {
	s, _, now := goalDB(b)
	for i := range 250 {
		noticeGoal(b, s, "a", fmt.Sprintf("done-%03d", i), i%3, now.Add(-time.Duration(i)*time.Minute))
	}
	b.ReportAllocs()
	for b.Loop() {
		items, err := s.RecentResults(b.Context(), "a", now)
		if err != nil || len(items) != 24 {
			b.Fatal(err, len(items))
		}
	}
}

func TestRecentResultsHonorOwnerExpiryAndDeletion(t *testing.T) {
	s, _, now := goalDB(t)
	noticeGoal(t, s, "a", "old", 2, now.Add(-8*24*time.Hour))
	noticeGoal(t, s, "b", "other-device", 2, now)
	noticeGoal(t, s, "a", "clock-skew", 2, now.Add(time.Hour))
	lower := noticeGoal(t, s, "a", "lower", 0, now)
	first := noticeGoal(t, s, "a", "urgent", 2, now.Add(-6*time.Hour))
	for i := range 103 {
		req := fmt.Sprintf("active-%03d", i)
		if _, err := s.Create("a", Input{Request: req, Title: req, Method: Manual}, now); err != nil {
			t.Fatal(err)
		}
	}
	rows, err := s.RecentResults(context.Background(), "a", now)
	if err != nil || len(rows) != 2 || rows[0].ID != first.ID || rows[1].ID != lower.ID || rows[1].Finished != now.UnixMilli() {
		t.Fatal(rows, err)
	}
	b, _ := json.Marshal(rows)
	for _, s := range []string{"private", "question", "example.com", "model", "sources", "run_id"} {
		if strings.Contains(string(b), s) {
			t.Fatalf("preview leaked %s", s)
		}
	}
	if err = s.Delete("a", first.ID, first.Version); err != nil {
		t.Fatal(err)
	}
	rows, err = s.RecentResults(context.Background(), "a", now)
	if err != nil || len(rows) != 1 || rows[0].ID != lower.ID {
		t.Fatal(rows, err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err = s.RecentResults(ctx, "a", now); err == nil {
		t.Fatal("cancelled read succeeded")
	}
}

func TestRecentResultsLimitAndFilter(t *testing.T) {
	s, _, now := goalDB(t)
	for i := range 30 {
		noticeGoal(t, s, "a", fmt.Sprintf("res%02d", i), 1, now.Add(-time.Duration(i)*time.Hour))
	}
	manual, err := s.Create("a", Input{Request: "manual", Title: "todo", Method: Manual, Days: 1}, now)
	if err != nil {
		t.Fatal(err)
	}
	_, err = s.Mutate("a", manual.ID, now, func(g *Goal) error { return g.Change(Command{Version: g.Version, Action: "check", Step: 1}, now, "") })
	if err != nil {
		t.Fatal(err)
	}
	rows, err := s.RecentResults(context.Background(), "a", now)
	if err != nil || len(rows) != 24 || rows[0].Title != "Result res00" || rows[23].Title != "Result res23" {
		t.Fatal(err, rows)
	}
	expired := noticeGoal(t, s, "b", "expired", 1, now)
	if _, err = s.db.Exec("UPDATE goals SET expires=? WHERE id=?", now.UnixMilli(), expired.ID); err != nil {
		t.Fatal(err)
	}
	rows, err = s.RecentResults(context.Background(), "b", now)
	if err != nil || len(rows) > 0 {
		t.Fatal(err, rows)
	}
}

func TestLiveResultSignalsAreScopedCoalescedAndSentAfterCommit(t *testing.T) {
	s, _, now := goalDB(t)
	one, leave := s.SubscribeResults("a")
	two, closeTwo := s.SubscribeResults("a")
	other, closeOther := s.SubscribeResults("b")
	defer closeOther()
	defer closeTwo()
	defer leave()
	wake := func(ch <-chan struct{}, want bool) {
		t.Helper()
		select {
		case <-ch:
			if !want {
				t.Fatal("unexpected result wakeup")
			}
		default:
			if want {
				t.Fatal("missing result wakeup")
			}
		}
	}
	for _, ch := range []<-chan struct{}{one, two, other} {
		wake(ch, true)
		wake(ch, false)
	}
	item, err := s.Create("a", Input{Request: "pending", Title: "Later", Method: Outline, Days: 2}, now)
	if err != nil {
		t.Fatal(err)
	}
	if _, err = s.Mutate("a", item.ID, now, func(g *Goal) error { g.State = "done"; return Conflict }); err != Conflict {
		t.Fatal(err)
	}
	wake(one, false)
	created := noticeGoal(t, s, "a", "first", 1, now)
	wake(one, true)
	items, err := s.RecentResults(t.Context(), "a", now)
	if err != nil || len(items) != 1 || items[0].ID != created.ID {
		t.Fatal("wake before visibility", err)
	}
	for i := 0; i < 10; i++ {
		noticeGoal(t, s, "a", fmt.Sprint("next", i), 1, now)
	}
	wake(one, true)
	wake(one, false)
	wake(two, true)
	wake(two, false)
	wake(other, false)
	leave()
	leave()
	noticeGoal(t, s, "a", "newer", 1, now)
	wake(one, false)
	wake(two, true)
	wake(other, false)
	closeTwo()
	closeOther()
	if len(s.results.byOwner) != 0 {
		t.Fatal("retained an unsubscribed device")
	}
}

func TestReadyResultSignalExcludesManualPrivateAndUnfinishedSteps(t *testing.T) {
	value := Goal{State: "done", Method: Web, Expires: 200, Steps: []Step{{State: "done", Result: "ok", Finished: 90}}, Completed: 1}
	if !completedResearch(value, 100) {
		t.Fatal("positive control")
	}
	for _, mutate := range []func(*Goal){
		func(g *Goal) { g.Origin = "generated" },
		func(g *Goal) { g.Method = Manual },
		func(g *Goal) { g.State = "held" },
		func(g *Goal) { g.Expires = 100 },
		func(g *Goal) { g.Completed = 0 },
		func(g *Goal) { g.Steps[0].State = "held" },
		func(g *Goal) { g.Steps[0].Result = " " },
		func(g *Goal) { g.Steps[0].Finished = 101 },
	} {
		bad := value
		bad.Steps = []Step{value.Steps[0]}
		mutate(&bad)
		if completedResearch(bad, 100) {
			t.Fatal("not a completed commissioned research result")
		}
	}
}
