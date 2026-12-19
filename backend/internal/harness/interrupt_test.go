package harness

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"path/filepath"
	"slices"
	"sync"
	"testing"
	"time"

	"phoneassistant/internal/storage"
)

func TestStopChatCompetesWithSubmission(t *testing.T) {
	rt := setup(t)
	for i := range 40 {
		id := fmt.Sprintf("interrupt-%d", i)
		var wg sync.WaitGroup
		wg.Go(func() {
			_, err := rt.StopChat("a", id)
			if err != nil {
				t.Error(err)
			}
		})
		cmd := storage.Command{RequestID: id, Prompt: "hold"}
		wg.Go(func() {
			_, err := rt.Submit("a", "chat", cmd)
			if err != nil && !errors.Is(err, ErrConflict) {
				t.Error(err)
			}
		})
		wg.Wait()
		rec, err := rt.Submit("a", "chat", cmd)
		if !errors.Is(err, ErrConflict) && (err != nil || rec.Status != "cancelled") {
			t.Fatal(rec, err)
		}
	}
}

type observedStop struct {
	started, stopped chan struct{}
	late             chan error
}

type spacedReply struct {
	spaces, content, finish chan struct{}
}

func (p spacedReply) Generate(ctx context.Context, _ Input, emit func(string) error) (Response, error) {
	for _, part := range []string{"", " ", "\n\t", "　"} {
		if err := emit(part); err != nil {
			return Response{}, err
		}
	}
	close(p.spaces)
	select {
	case <-ctx.Done():
		return Response{}, ctx.Err()
	case <-p.content:
	}
	if err := emit("明天"); err != nil {
		return Response{}, err
	}
	select {
	case <-ctx.Done():
		return Response{}, ctx.Err()
	case <-p.finish:
		return Response{}, emit("见。")
	}
}

func TestFirstChatBatchPreservesSpacesWithoutPublishingBlankText(t *testing.T) {
	rt := setup(t)
	p := spacedReply{make(chan struct{}), make(chan struct{}), make(chan struct{})}
	rt.model = p
	r, err := rt.Submit("a", "chat", storage.Command{RequestID: "spaces", Prompt: "test"})
	if err != nil {
		t.Fatal(err)
	}
	select {
	case <-p.spaces:
	case <-time.After(3 * time.Second):
		t.Fatal("provider did not emit")
	}
	changed := rt.db.Changes()
	select {
	case <-changed:
		t.Fatal("empty or whitespace-only chunk triggered an update")
	case <-time.After(150 * time.Millisecond):
	}
	if current, err := rt.db.Get("a", "chat", r.ID); err != nil || current.Version != 1 {
		t.Fatal("unexpected blank commit", err)
	}
	close(p.content)
	select {
	case <-changed:
	case <-time.After(3 * time.Second):
		t.Fatal("first text never published")
	}
	first, err := rt.db.Get("a", "chat", r.ID)
	if err != nil || first.Version != 2 || first.Status != "running" || first.Output != " \n\t　明天" {
		t.Fatal("incorrect first batch", err)
	}
	close(p.finish)
	final := waitRecord(t, rt, r.ID, 3*time.Second)
	if final.Status != "succeeded" || final.Output != first.Output+"见。" {
		t.Fatal("lost or duplicated output")
	}
}

func (p observedStop) Generate(ctx context.Context, _ Input, emit func(string) error) (Response, error) {
	if err := emit("first committed sentence"); err != nil {
		return Response{}, err
	}
	close(p.started)
	<-ctx.Done()
	close(p.stopped)
	p.late <- emit("must never appear after interruption")
	return Response{}, ctx.Err()
}

func TestInterruptReachesProviderBeforeBlockedSQLiteButWaitsForDurableReceipt(t *testing.T) {
	for _, method := range []string{"request", "id"} {
		t.Run(method, func(t *testing.T) {
			rt := setup(t)
			p := observedStop{make(chan struct{}), make(chan struct{}), make(chan error, 1)}
			rt.model = p
			r, err := rt.Submit("a", "chat", storage.Command{RequestID: "quick", Prompt: "wait"})
			if err != nil {
				t.Fatal(err)
			}
			select {
			case <-p.started:
			case <-time.After(2 * time.Second):
				t.Fatal("provider never started")
			}
			// An ID guessed in another space must not affect the in-flight provider.
			if _, err = rt.Cancel("b", "chat", r.ID); !errors.Is(err, sql.ErrNoRows) {
				t.Fatal("cross device", err)
			}
			if _, err = rt.Cancel("a", "task", r.ID); !errors.Is(err, sql.ErrNoRows) {
				t.Fatal("wrong kind", err)
			}
			r.TaskIDs = []string{"changed by caller"}
			deadline := time.Now().Add(3 * time.Second)
			for {
				stored, err := rt.db.Get("a", "chat", r.ID)
				if err != nil {
					t.Fatal(err)
				}
				if stored.Version == 2 && stored.Output == "first committed sentence" {
					break
				}
				if time.Now().After(deadline) {
					t.Fatal("intermediate update not committed")
				}
				time.Sleep(5 * time.Millisecond)
			}
			conn, err := rt.db.DB.Conn(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			done := make(chan error, 1)
			go func() {
				if method == "request" {
					_, e := rt.StopChat("a", "quick")
					done <- e
				} else {
					_, e := rt.Cancel("a", "chat", r.ID)
					done <- e
				}
			}()
			select {
			case <-p.stopped:
			case <-time.After(1 * time.Second):
				t.Fatal("database wait blocked provider interruption")
			}
			select {
			case err := <-done:
				t.Fatal("acknowledged before durable commit", err)
			default:
			}
			if err = conn.Close(); err != nil {
				t.Fatal(err)
			}
			select {
			case err = <-done:
				if err != nil {
					t.Fatal(err)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("missing receipt")
			}
			select {
			case err = <-p.late:
				if !errors.Is(err, context.Canceled) {
					t.Fatal("accepted late output", err)
				}
			case <-time.After(3 * time.Second):
				t.Fatal("late output never checked")
			}
			record, err := rt.Cancel("a", "chat", r.ID)
			if err != nil || record.Status != "cancelled" || record.Version != 3 || record.Output != "first committed sentence" || len(record.TaskIDs) != 0 {
				t.Fatal(record, err)
			}
			t.Logf(`PA_EVAL {"id":"S02","method":%q,"stopped_before_release":true,"early_ack":false,"late_rejected":true,"status":%q,"version":%d}`, method, record.Status, record.Version)
		})
	}
}

type blockingProvider struct {
	start chan struct{}
	late  chan error
}

type pairedStops struct{ started, stopped chan string }

func (p pairedStops) Generate(ctx context.Context, in Input, emit func(string) error) (Response, error) {
	p.started <- in.Prompt
	<-ctx.Done()
	p.stopped <- in.Prompt
	return Response{}, ctx.Err()
}

func TestStopOtherOwnerIsNotQueuedBehindDurableWrite(t *testing.T) {
	rt := setup(t)
	p := pairedStops{make(chan string, 2), make(chan string, 2)}
	rt.model = p
	turns := make(map[string]storage.Record)
	for _, owner := range []string{"a", "b"} {
		r, err := rt.Submit(owner, "chat", storage.Command{RequestID: "same-request", Prompt: owner})
		if err != nil {
			t.Fatal(err)
		}
		turns[owner] = r
		select {
		case got := <-p.started:
			if got != owner {
				t.Fatal(got)
			}
		case <-time.After(2 * time.Second):
			t.Fatal("provider did not start")
		}
	}
	conn, err := rt.db.DB.Conn(t.Context())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	done := make(chan error, 2)
	for _, owner := range []string{"a", "b"} {
		go func() {
			if owner == "a" {
				_, err := rt.StopChat(owner, "same-request")
				done <- err
			} else {
				_, err := rt.Cancel(owner, "chat", turns[owner].ID)
				done <- err
			}
		}()
		select {
		case got := <-p.stopped:
			if got != owner {
				t.Fatal("wrong owner", got)
			}
		case <-time.After(time.Second):
			t.Fatal("SQLite stalled a different owner's upstream cancellation", owner)
		}
		select {
		case err := <-done:
			t.Fatal("durable receipt returned before releasing SQLite", err)
		default:
		}
	}
	if err = conn.Close(); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		select {
		case err := <-done:
			if err != nil {
				t.Fatal(err)
			}
		case <-time.After(3 * time.Second):
			t.Fatal("missing durable receipt")
		}
	}
	rt.Close()
	for owner, r := range turns {
		final, err := rt.db.Get(owner, "chat", r.ID)
		if err != nil || final.Status != "cancelled" || final.Version != 2 {
			t.Fatal("unexpected final record", final, err)
		}
	}
}

func (p blockingProvider) Generate(ctx context.Context, _ Input, emit func(string) error) (Response, error) {
	if err := emit("partial"); err != nil {
		return Response{}, err
	}
	p.start <- struct{}{}
	<-ctx.Done()
	p.late <- emit("must be discarded")
	return Response{}, ctx.Err()
}

// This includes durable commit and acknowledgment from a running provider.
// Use -benchtime=1000x for percentiles. No HTTP, speech or external model time.
func BenchmarkInterrupt(b *testing.B) {
	db, err := storage.Open(filepath.Join(b.TempDir(), "interrupt.sqlite"))
	if err != nil {
		b.Fatal(err)
	}
	defer db.DB.Close()
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('device','phone',x'01')"); err != nil {
		b.Fatal(err)
	}
	p := blockingProvider{make(chan struct{}, 1), make(chan error, 1)}
	rt := New(db, p)
	defer rt.Close()
	samples := make([]time.Duration, 0)
	i := 0
	for b.Loop() {
		i++
		id := fmt.Sprintf("i-%d", i)
		rec, err := rt.Submit("device", "chat", storage.Command{RequestID: id, Prompt: "wait"})
		if err != nil {
			b.Fatal(err)
		}
		<-p.start
		start := time.Now()
		stopped, err := rt.StopChat("device", id)
		if err != nil || stopped == nil || stopped.ID != rec.ID || stopped.Status != "cancelled" {
			b.Fatal(stopped, err)
		}
		if err := <-p.late; !errors.Is(err, context.Canceled) {
			b.Fatal("late stream accepted", err)
		}
		samples = append(samples, time.Since(start))
		final, err := db.Get("device", "chat", rec.ID)
		if err != nil || final.Output != stopped.Output || final.Version != stopped.Version {
			b.Fatal(final, err)
		}
	}
	rt.Close()
	if len(rt.active) != 0 || len(rt.chatID) != 0 {
		b.Fatal("leaked active runs")
	}
	slices.Sort(samples)
	for _, pct := range []int{50, 95, 99} {
		b.ReportMetric(float64(samples[(len(samples)*pct-1)/100])/float64(time.Millisecond), fmt.Sprintf("p%d-ms", pct))
	}
}
