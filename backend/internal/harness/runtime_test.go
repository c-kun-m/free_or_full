package harness

import (
	"context"
	"database/sql"
	"errors"
	"path/filepath"
	"phoneassistant/internal/storage"
	"sync"
	"testing"
	"time"
)

func setup(t *testing.T) *Runtime {
	t.Helper()
	db, err := storage.Open(filepath.Join(t.TempDir(), "test.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { db.DB.Close() })
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','phone',x'01'),('b','watch',x'02')"); err != nil {
		t.Fatal(err)
	}
	rt := New(db, DemoModel{})
	t.Cleanup(rt.Close)
	return rt
}

func TestConcurrentRetryAndSupersession(t *testing.T) {
	rt := setup(t)
	cmd := storage.Command{RequestID: "one", Prompt: "hold"}
	var wg sync.WaitGroup
	ids := make(chan string, 16)
	for range 16 {
		wg.Go(func() {
			rec, err := rt.Submit("a", "chat", cmd)
			if err != nil {
				t.Error(err)
				return
			}
			ids <- rec.ID
		})
	}
	wg.Wait()
	close(ids)
	id := <-ids
	for other := range ids {
		if id != other {
			t.Fatal("duplicate request")
		}
	}
	second, err := rt.Submit("a", "chat", storage.Command{RequestID: "two", Prompt: "new"})
	if err != nil {
		t.Fatal(err)
	}
	r, err := rt.db.Get("a", "chat", id)
	if err != nil || r.Status != "cancelled" {
		t.Fatal(r, err)
	}
	if _, err = rt.Cancel("b", "chat", second.ID); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("cross-device cancel", err)
	}
	if _, err = rt.Submit("b", "chat", storage.Command{RequestID: "steal", ConversationID: second.ConversationID, Prompt: "?"}); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("cross-device continuation", err)
	}
	rt.Close()
	end, err := rt.db.Get("a", "chat", id)
	if err != nil || end.Version != r.Version || end.Output != r.Output {
		t.Fatal("late update")
	}
}

func TestTaskQueueIsolation(t *testing.T) {
	rt := setup(t)
	submit := func(id, prompt string) string {
		rec, err := rt.Submit("a", "task", storage.Command{RequestID: id, Prompt: prompt})
		if err != nil {
			t.Fatal(err)
		}
		return rec.ID
	}
	first := submit("1", "hold")
	queued := submit("2", "approval")
	if r, err := rt.Cancel("a", "task", queued); err != nil || r.Status != "cancelled" {
		t.Fatal(r, err)
	}
	ready := submit("3", "approval")
	if _, err := rt.Cancel("a", "task", first); err != nil {
		t.Fatal(err)
	}
	for until := time.Now().Add(3 * time.Second); time.Now().Before(until); time.Sleep(time.Millisecond) {
		r, err := rt.db.Get("a", "task", ready)
		if err != nil {
			t.Fatal(err)
		}
		if r.Approval == nil {
			continue
		}
		id := r.Approval.ID
		if err := rt.Decide("b", r.ID, id, true); !errors.Is(err, sql.ErrNoRows) {
			t.Fatal(err)
		}
		if err := rt.Decide("a", r.ID, id, false); err != nil {
			t.Fatal(err)
		}
		if err := rt.Decide("a", r.ID, id, true); !errors.Is(err, ErrConflict) {
			t.Fatal("approval reused")
		}
		return
	}
	t.Fatal("queue did not advance")
}

func TestInterruptedChatRetainsOnlyPublishedText(t *testing.T) {
	rt := setup(t)
	rec, err := rt.Submit("a", "chat", storage.Command{RequestID: "partial", Prompt: "hold"})
	if err != nil {
		t.Fatal(err)
	}
	for until := time.Now().Add(3 * time.Second); time.Now().Before(until); time.Sleep(10 * time.Millisecond) {
		live, err := rt.db.Get("a", "chat", rec.ID)
		if err != nil {
			t.Fatal(err)
		}
		if live.Output == "" {
			continue
		}
		if live.Status != "running" {
			t.Fatal(live)
		}
		end, err := rt.Cancel("a", "chat", rec.ID)
		if err != nil || end.Status != "cancelled" || end.Output != live.Output {
			t.Fatal(end, err)
		}
		rt.Close()
		persisted, err := rt.db.Get("a", "chat", rec.ID)
		if err != nil || persisted.Version != end.Version {
			t.Fatal(persisted, err)
		}
		return
	}
	t.Fatal("no partial output")
}

func TestLoopChargesFollowUp(t *testing.T) {
	count := 0
	err := Loop(context.Background(), DemoModel{}, Input{Prompt: "demo:clock"}, 3, func(ctx context.Context, fn func(context.Context) error) error {
		count++
		if count > 1 {
			return ErrBusy
		}
		return fn(ctx)
	}, func(string) error { t.Fatal("unapproved call emitted a result"); return nil })
	if count != 2 || !errors.Is(err, ErrBusy) {
		t.Fatalf("attempts=%d err=%v", count, err)
	}
}
