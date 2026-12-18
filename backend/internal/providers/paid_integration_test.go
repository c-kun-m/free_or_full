package providers

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

// Exercise the actual scheduler, tariff transaction, DeepSeek transport and
// draft transaction together. fixture pins a loopback TLS test server.
func TestDreamToDeepSeekReceiptEndToEnd(t *testing.T) {
	var calls atomic.Int32
	provider := fixture(t, func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
		var body struct {
			Stream   bool
			Messages []struct{ Content string }
		}
		if r.URL.Path != "/chat/completions" || json.NewDecoder(r.Body).Decode(&body) != nil ||
			body.Stream || len(body.Messages) != 1 || !strings.Contains(body.Messages[0].Content, "合成资料") {
			t.Error("unexpected metered request")
		}
		io.WriteString(w, completeReceipt)
	})
	db, err := storage.Open(filepath.Join(t.TempDir(), "test.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	if _, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('phone','phone',x'01')"); err != nil {
		t.Fatal(err)
	}
	caps := budget.HostLimits{DailyFen: 211, MonthlyFen: 800}
	jobs, err := scheduler.NewConfigured(db.DB, provider, provider.Background(), caps, nil)
	if err != nil {
		t.Fatal(err)
	}
	defer jobs.Close()
	now := time.Date(2026, 12, 22, 18, 30, 0, 0, time.UTC)
	jobs.Ledger, err = budget.OpenLimited(db.DB, func() time.Time { return now }, jobs.Ledger.Models(), caps)
	if err != nil {
		t.Fatal(err)
	}
	p, err := jobs.Ledger.Preset("light")
	if err != nil {
		t.Fatal(err)
	}
	p.DreamEnabled = true
	p.PriceID = budget.PriceID
	p.DailyFen = 211
	p.MonthlyFen = 800
	p.Routes["memory"] = budget.Route{Limit: 3, Model: budget.Flash}
	if _, err = jobs.Configure("phone", p); err != nil {
		t.Fatal(err)
	}
	if _, err = jobs.Memory.Enqueue("phone", memory.Note{Request: "unit", Category: "memory", Text: "合成资料"}); err != nil {
		t.Fatal(err)
	}
	if err = jobs.Tick(now); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	for {
		r, err := jobs.Latest("phone")
		if err != nil {
			t.Fatal(err)
		}
		if r != nil && r.Status != "running" {
			if r.Status != "succeeded" || r.Output != "" {
				t.Fatal(r)
			}
			break
		}
		select {
		case <-ctx.Done():
			t.Fatal("timed out")
		case <-time.After(5 * time.Millisecond):
		}
	}
	if err = jobs.Tick(now); err != nil {
		t.Fatal(err)
	}
	total, err := jobs.Ledger.Usage("phone")
	if err != nil || total.Today != 1 || total.TodayMicro != 102 || total.MonthMicro != 102 || total.HeldMicro != 0 || total.UnknownMicro != 0 {
		t.Fatal(total, err)
	}
	drafts, err := jobs.Memory.List("phone", "")
	if err != nil || len(drafts) != 1 || drafts[0].State != "pending" || drafts[0].Text != "摘要" || calls.Load() != 1 {
		t.Fatal("unexpected draft or call count", err)
	}
}
