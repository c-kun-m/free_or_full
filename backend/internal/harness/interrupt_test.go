package harness

import (
	"context"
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

type blockingProvider struct {
	start chan struct{}
	late  chan error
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
