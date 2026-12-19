//go:build evalperf

package harness

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/storage"
)

type tracePoint struct {
	name string
	time float64
}
type timedProvider struct {
	now              func() float64
	started, stopped chan tracePoint
	late             chan error
}

func (p timedProvider) Generate(ctx context.Context, in Input, emit func(string) error) (Response, error) {
	if err := emit("partial"); err != nil {
		return Response{}, err
	}
	p.started <- tracePoint{in.Prompt, p.now()}
	<-ctx.Done()
	p.stopped <- tracePoint{in.Prompt, p.now()}
	p.late <- emit("must never commit")
	return Response{}, ctx.Err()
}

type timedStop struct {
	ref         storage.Record
	start, done float64
	end         *storage.Record
	err         error
}

func receiveTimed[T any](t *testing.T, ch <-chan T) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(8 * time.Second):
		t.Fatal("timeout waiting for sample")
		var zero T
		return zero
	}
}

// Concurrent cancellation uses separate owners. The same owner supersedes a
// running chat, so many sockets on one device would not test this workload.
func TestEvaluationStopLatency(t *testing.T) {
	now := benchclock.New()
	for round := 1; round <= 3; round++ {
		for _, width := range []int{1, 4} {
			t.Run(fmt.Sprintf("round%d_width%d", round, width), func(t *testing.T) {
				p := timedProvider{now, make(chan tracePoint, width), make(chan tracePoint, width), make(chan error, width)}
				rt, _ := evaluationRuntime(t, p, "eval/hold")
				if _, err := rt.db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('c','third',x'03'),('d','fourth',x'04')"); err != nil {
					t.Fatal(err)
				}
				for batch := -2; batch < 100/width; batch++ {
					refs := make([]storage.Record, 0, width)
					submitted := map[string]float64{}
					for i := 0; i < width; i++ {
						key := fmt.Sprintf("trial-%d-%d", batch+2, i)
						submitted[key] = now()
						ref, err := rt.Submit(string(rune('a'+i)), "chat", storage.Command{RequestID: key, ModelID: "eval/hold", Prompt: key})
						if err != nil {
							t.Fatal(err)
						}
						refs = append(refs, ref)
					}
					ready := map[string]float64{}
					for range width {
						point := receiveTimed(t, p.started)
						ready[point.name] = point.time
					}
					start := make(chan struct{})
					result := make(chan timedStop, width)
					for _, ref := range refs {
						go func() {
							<-start
							begin := now()
							end, err := rt.StopChat(ref.Device, ref.RequestID)
							result <- timedStop{ref, begin, now(), end, err}
						}()
					}
					close(start)
					signals := map[string]float64{}
					for range width {
						point := receiveTimed(t, p.stopped)
						signals[point.name] = point.time
					}
					for range width {
						if err := receiveTimed(t, p.late); !errors.Is(err, context.Canceled) {
							t.Fatal("accepted late text", err)
						}
					}
					for range width {
						s := receiveTimed(t, result)
						key := s.ref.RequestID
						if s.err != nil || s.end == nil || s.end.Status != "cancelled" || s.end.ID != s.ref.ID {
							t.Fatal("invalid receipt", s.err)
						}
						final, err := rt.db.Get(s.ref.Device, "chat", s.ref.ID)
						if err != nil || final.Output != s.end.Output || final.Version != s.end.Version || final.Status != "cancelled" {
							t.Fatal("terminal state changed", err)
						}
						if signals[key] < s.start || ready[key] < submitted[key] || s.done < s.start {
							t.Fatal("missing or non-monotonic sample", key)
						}
						if batch >= 0 {
							evalLog(t, map[string]any{
								"id": "PSTOP", "round": round, "width": width, "request": key,
								"first_emit_ms":        (ready[key] - submitted[key]) / 1000,
								"provider_observed_ms": (signals[key] - s.start) / 1000,
								"durable_ack_ms":       (s.done - s.start) / 1000,
								"late_rejected":        true, "status": final.Status,
							})
						}
					}
				}
				rt.Close()
				if len(rt.active) != 0 || len(rt.chatID) != 0 {
					t.Fatal("leaked runs")
				}
			})
		}
	}
}
