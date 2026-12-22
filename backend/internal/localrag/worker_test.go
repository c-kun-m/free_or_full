package localrag

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/retrieval"
)

func TestProcessFixture(t *testing.T) {
	if os.Getenv("PA_RAG_PROCESS_FIXTURE") != "yes" {
		t.Skip("child process only")
	}
	in := bufio.NewScanner(os.Stdin)
	if !in.Scan() || !json.Valid(in.Bytes()) {
		os.Exit(3)
	}
	fmt.Printf("{\"ready\":true,\"interruptible\":%t}\n", os.Getenv("PA_RAG_SOFT_CANCEL") == "yes")
	for in.Scan() {
		var q job
		if json.Unmarshal(in.Bytes(), &q) != nil || len(q.Texts) == 0 {
			os.Exit(4)
		}
		switch q.Texts[0] {
		case "abort", "raced":
			if !in.Scan() || in.Text() != `{"cancel":true}` {
				os.Exit(7)
			}
			if q.Texts[0] == "abort" {
				fmt.Println(`{"failed":true}`)
			} else {
				// The graph finished before the control could be processed.
				fmt.Println(`{"scores":[-10.2]}`)
			}
			continue
		case "stall":
			time.Sleep(10 * time.Second)
		case "bad":
			fmt.Println("invalid")
			continue
		case "big":
			fmt.Println(strings.Repeat("x", 600<<10))
			continue
		case "empty":
			fmt.Println(`{"vectors":[[0,0]]}`)
			continue
		}
		fmt.Println(`{"scores":[2.1]}`)
	}
	os.Exit(0)
}

func fixture(t *testing.T) *Worker {
	return fakeProcess(t, false)
}

func fakeProcess(t *testing.T, soft bool) *Worker {
	t.Helper()
	exe, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	w := &Worker{revision: "v1", gate: make(chan struct{}, 1), command: func() *exec.Cmd {
		c := exec.Command(exe, "-test.run=^TestProcessFixture$")
		c.Env = append(os.Environ(), "PA_RAG_PROCESS_FIXTURE=yes")
		if soft {
			c.Env = append(c.Env, "PA_RAG_SOFT_CANCEL=yes")
		}
		hideWorker(c)
		return c
	}}
	w.life, w.cancel = context.WithCancel(t.Context())
	t.Cleanup(func() { w.Close() })
	ctx, cancel := context.WithTimeout(t.Context(), 5*time.Second)
	defer cancel()
	if err = w.start(ctx); err != nil {
		t.Fatal(err)
	}
	return w
}

func TestCancellableWorkerDrainsExactlyOneReply(t *testing.T) {
	w := fakeProcess(t, true)
	before := w.child
	if !before.interruptible {
		t.Fatal("missing capability")
	}
	checks := 0
	authorized := func() bool { checks++; return true }
	for _, request := range []string{"abort", "raced", "abort"} {
		ctx, cancel := context.WithTimeout(t.Context(), 80*time.Millisecond)
		scores, err := w.ScorePairs(ctx, "v1", "q", []string{request}, authorized)
		cancel()
		if !errors.Is(err, context.DeadlineExceeded) || scores != nil {
			t.Fatal("cancelled result escaped", scores, err)
		}
		scores, err = w.ScorePairs(t.Context(), "v1", "second", []string{"ok"}, authorized)
		if err != nil || len(scores) != 1 || scores[0] != 2.1 || w.child != before {
			t.Fatal("worker restarted or returned a late answer", scores, err)
		}
	}
	if checks != 6 {
		t.Fatal("silent replay", checks)
	}
}

func TestUnresponsiveWorkerWithCancelSupportStillRestarts(t *testing.T) {
	w := fakeProcess(t, true)
	before := w.child
	ctx, cancel := context.WithTimeout(t.Context(), 100*time.Millisecond)
	defer cancel()
	ok := func() bool { return true }
	start := time.Now()
	if _, err := w.ScorePairs(ctx, "v1", "q", []string{"stall"}, ok); !errors.Is(err, context.DeadlineExceeded) ||
		time.Since(start) > 2*time.Second {
		t.Fatal("watchdog failed", err)
	}
	scores, err := w.ScorePairs(t.Context(), "v1", "q", []string{"ok"}, ok)
	if err != nil || len(scores) != 1 || scores[0] != 2.1 || w.child == before {
		t.Fatal("did not replace hung worker", err, scores)
	}
}

func TestFailClosedAndRecover(t *testing.T) {
	if _, err := Open(t.Context(), t.TempDir()); !errors.Is(err, ErrSetup) {
		t.Fatal("setup check", err)
	}
	w := fixture(t)
	checks := 0
	allow := func() bool { checks++; return true }
	if _, err := w.Encode(t.Context(), "v2", []string{"a"}, allow); err == nil || checks != 0 {
		t.Fatal("wrong version")
	}
	if _, err := w.Encode(t.Context(), "v1", []string{"a"}, func() bool { return false }); !errors.Is(err, retrieval.ErrChanged) {
		t.Fatal("authorization", err)
	}
	if _, err := w.Encode(t.Context(), "v1", []string{"empty"}, allow); err == nil {
		t.Fatal("wrong dimensions")
	}
	for _, payload := range []string{"stall", "big", "bad"} {
		ctx, cancel := context.WithTimeout(t.Context(), 200*time.Millisecond)
		if _, err := w.ScorePairs(ctx, "v1", "q", []string{payload}, allow); err == nil {
			t.Fatal("unexpected success")
		}
		cancel()
		got, err := w.ScorePairs(t.Context(), "v1", "q", []string{"ok"}, allow)
		if err != nil || len(got) != 1 || got[0] != 2.1 {
			t.Fatal("failed to restart", err)
		}
	}
	if checks != 7 {
		t.Fatal("unexpected retries", checks)
	}
	w.Close()
	if _, err := w.ScorePairs(t.Context(), "v1", "q", []string{"closed"}, allow); err == nil {
		t.Fatal("used after close")
	}
}

func TestShutdownCancelsCurrentJob(t *testing.T) {
	w := fixture(t)
	ready := make(chan struct{})
	done := make(chan error, 1)
	go func() {
		_, err := w.ScorePairs(t.Context(), "v1", "q", []string{"stall"}, func() bool { close(ready); return true })
		done <- err
	}()
	select {
	case <-ready:
	case <-time.After(3 * time.Second):
		t.Fatal("dispatch failed")
	}
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	if _, err := w.Encode(ctx, "v1", []string{"queued"}, func() bool { t.Fatal("late dispatch"); return true }); err == nil {
		t.Fatal("queue not cancelled")
	}
	start := time.Now()
	w.Close()
	if err := <-done; err == nil || time.Since(start) > 2*time.Second {
		t.Fatal("shutdown blocked", err)
	}
}
