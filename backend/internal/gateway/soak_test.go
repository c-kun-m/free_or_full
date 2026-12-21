//go:build evalperf

package gateway

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strconv"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"phoneassistant/internal/benchclock"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/scheduler"
	"phoneassistant/internal/storage"
)

const soakChat = "ollama/soak"
const soakRanker = "ollama/soak-ranker"

// Only the upstream is controlled. The SQLite WAL, Go HTTP router, token,
// TLS, event fan-out, image decoder, scheduler and retrieval are real.
type soakModel struct{ focus *soakFocusProbe }

func (soakModel) VisionModels() []string { return []string{soakChat} }
func (soakModel) EmbeddingModel() string { return soakRanker }
func (soakModel) EmbedLocal(ctx context.Context, texts []string, valid func() bool) ([][]float64, error) {
	if ctx.Err() != nil || !valid() || len(texts) != 7 {
		return nil, harness.ErrInvalid
	}
	out := make([][]float64, len(texts))
	for i, text := range texts {
		out[i] = []float64{0, 1}
		if i == 0 || strings.Contains(text, "南门") {
			out[i] = []float64{1, 0}
		}
		if strings.Contains(text, "西门") {
			out[i] = []float64{0.8, 0.6}
		}
	}
	return out, nil
}
func (m soakModel) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	if in.Model != soakChat || len(in.History) != 0 {
		return harness.Response{}, harness.ErrInvalid
	}
	if m.focus != nil && strings.HasSuffix(in.Prompt, focusQuestion) && !m.focus.check(in) {
		return harness.Response{}, harness.ErrInvalid
	}
	if in.Prompt == "hold" {
		if err := emit("first"); err != nil {
			return harness.Response{}, err
		}
		<-ctx.Done()
		_ = emit("late")
		return harness.Response{}, ctx.Err()
	}
	if strings.Contains(in.Prompt, "茶园") && (!strings.Contains(in.Prompt, "南门") || !strings.Contains(in.Prompt, "西门")) {
		return harness.Response{}, harness.ErrInvalid
	}
	if err := emit("first"); err != nil {
		return harness.Response{}, err
	}
	select {
	case <-ctx.Done():
		return harness.Response{}, ctx.Err()
	case <-time.After(45 * time.Millisecond):
	}
	return harness.Response{}, emit(" last")
}

type soakClient struct {
	t              *testing.T
	server         *httptest.Server
	token          string
	sockets        [3]*websocket.Conn
	cursor         int64
	image          []byte
	stats          soakStats
	afterImageText func(int)
	interrupts     bool
	research       *soakResearch
	focus          *soakFocus
	sent           int
	now            func() float64
}

type soakStats struct {
	Iter, Completed, Stopped, Images, Rankings, EarlyStops, Retries, Reconnects, Replays, Events int
}

func (c *soakClient) request(ctx context.Context, method, path string, body any, status int, target any) {
	c.t.Helper()
	data, err := json.Marshal(body)
	if err != nil {
		c.t.Fatal(err)
	}
	req, err := http.NewRequestWithContext(ctx, method, c.server.URL+path, bytes.NewReader(data))
	if err != nil {
		c.t.Fatal(err)
	}
	req.Header.Set("Content-Type", "application/json")
	if c.token != "" {
		req.Header.Set("Authorization", "Bearer "+c.token)
	}
	response, err := c.server.Client().Do(req)
	if err != nil {
		c.t.Fatal("request failed", path, err)
	}
	defer response.Body.Close()
	raw, err := io.ReadAll(io.LimitReader(response.Body, 2<<20))
	if err != nil || response.StatusCode != status {
		c.t.Fatal("unexpected reply", method, path, response.StatusCode, err)
	}
	if target != nil && json.Unmarshal(raw, target) != nil {
		c.t.Fatal("invalid body", path)
	}
}

func (c *soakClient) connect(ctx context.Context, i int, after int64) {
	c.t.Helper()
	if c.sockets[i] != nil {
		c.sockets[i].CloseNow()
		c.stats.Reconnects++
	}
	url := "wss" + strings.TrimPrefix(c.server.URL, "https") + "/v1/events?after=" + strconv.FormatInt(after, 10)
	if c.interrupts && i == 0 {
		url += "&interrupt=1"
	}
	ws, _, err := websocket.Dial(ctx, url, &websocket.DialOptions{HTTPClient: c.server.Client(),
		HTTPHeader: http.Header{"Authorization": []string{"Bearer " + c.token}}})
	if err != nil {
		c.t.Fatal("dial failed", err)
	}
	c.sockets[i] = ws
}

func (c *soakClient) event(ctx context.Context, id string) storage.Event {
	c.t.Helper()
	var first storage.Event
	for i, socket := range c.sockets {
		var e storage.Event
		var err error
		if i == 0 && c.research != nil && c.research.pending {
			err = c.readDuringCompletion(ctx, &e)
		} else {
			err = wsjson.Read(ctx, socket, &e)
		}
		if err != nil {
			c.t.Fatal("event missing", i, err)
		}
		if i == 0 {
			first = e
		}
		if e != first || e.Payload.ChatID != id || e.Seq != c.cursor+1 {
			c.t.Fatal("stream gap, stale event or inconsistent fan-out", i, c.cursor, e.Seq)
		}
	}
	c.cursor = first.Seq
	c.stats.Events++
	return first
}

// Sample the client-visible critical path only. For example, event wait
// includes outstanding generation, commits and delivery to all three sockets.
func (c *soakClient) cycle(index int, phases map[string]int64) float64 {
	c.t.Helper()
	ctx, cancel := context.WithTimeout(c.t.Context(), 12*time.Second)
	defer cancel()
	start := time.Now()
	var origin, last int64
	if phases != nil {
		origin = int64(c.now())
	}
	mark := func(name string) {
		if phases != nil {
			now := int64(c.now()) - origin
			phases[name] += now - last
			last = now
		}
	}
	finish := func() float64 {
		if phases == nil {
			return float64(time.Since(start).Microseconds()) / 1000
		}
		mark("verify")
		return float64(last) / 1000
	}
	slot := index % 8
	cmd := storage.Command{RequestID: fmt.Sprintf("cycle-%d", index), ModelID: soakChat, Prompt: "short"}
	if slot == 1 || slot == 3 || slot == 7 {
		cmd.Prompt = "hold"
	}
	if slot == 4 {
		cmd.Prompt = "茶园"
		cmd.UseMemory = true
		cmd.EmbeddingModel = soakRanker
	}
	if c.focus != nil && (slot == 0 || slot == 5) {
		cmd.Prompt = focusQuestion
		cmd.UseMemory = true
		cmd.FocusedMemory = true
	}
	c.stats.Iter++
	interrupt := func() {
		if c.interrupts {
			if err := c.sockets[0].Write(ctx, websocket.MessageText, []byte("stop "+cmd.RequestID)); err != nil {
				c.t.Fatal("stop signal write failed", err)
			}
			c.sent++
		}
	}
	stop := func() {
		interrupt()
		var ack struct {
			Accepted  bool
			RequestID string `json:"request_id"`
		}
		c.request(ctx, "POST", "/v2/chat-stops", map[string]string{"request_id": cmd.RequestID}, 200, &ack)
		if !ack.Accepted || ack.RequestID != cmd.RequestID {
			c.t.Fatal("stop not acknowledged")
		}
		mark("stop")
	}
	if slot == 6 {
		stop()
		c.request(ctx, "POST", "/v1/chats", cmd, 409, nil)
		mark("reject")
		c.stats.EarlyStops++
		return finish()
	}
	var body any = cmd
	path := "/v1/chats"
	image := slot == 2 || slot == 7
	if image {
		c.stats.Images++
		body = harness.ImageRequest{RequestID: cmd.RequestID, ModelID: soakChat, Prompt: cmd.Prompt, JPEG: c.image}
		path = "/v2/image-chats"
	}
	var rec storage.Record
	c.request(ctx, "POST", path, body, 202, &rec)
	mark("submit")
	if rec.Version != 1 || rec.Chat == nil || rec.HasImage != image {
		c.t.Fatal("bad acceptance")
	}
	if slot == 1 {
		stop()
	}
	version := 0
	for {
		before := c.cursor
		e := c.event(ctx, rec.ID)
		mark("events")
		version++
		if e.Payload.Version != version {
			c.t.Fatal("version gap", version, e.Payload.Version)
		}
		if e.Payload.Status == "running" {
			if (slot == 3 || slot == 7) && version == 2 {
				if slot == 3 && c.research != nil {
					c.finishResearch(index)
					mark("research")
				}
				if slot == 7 && c.afterImageText != nil {
					c.afterImageText(index + 1)
					mark("faultCheck")
				}
				interrupt()
				c.request(ctx, "POST", "/v1/chats/"+rec.ID+"/cancel", nil, 200, nil)
				mark("stop")
			}
			continue
		}
		if slot == 3 && c.research != nil {
			c.verifyResearch(ctx)
			mark("research")
		}
		if slot == 5 {
			i := (index / 8) % len(c.sockets)
			c.connect(ctx, i, before)
			var replay storage.Event
			if err := wsjson.Read(ctx, c.sockets[i], &replay); err != nil || replay != e {
				c.t.Fatal("replayed event differs", err)
			}
			c.stats.Replays++
			if i == 0 && c.research != nil {
				c.watchResearch(ctx)
			}
			mark("replay")
		}
		var final, again storage.Record
		c.request(ctx, "GET", "/v1/chats/"+rec.ID, nil, 200, &final)
		mark("read")
		if cmd.FocusedMemory {
			c.rotateFocus(ctx, slot, cmd, final)
			mark("focus")
		}
		c.request(ctx, "POST", path, body, 202, &again)
		mark("retry")
		c.stats.Retries++
		if final.Version != version || final.ID != rec.ID || final.Status != e.Payload.Status ||
			again.ID != rec.ID || again.Version != version || again.Status != final.Status || again.RecallRoute != final.RecallRoute || again.Output != final.Output {
			c.t.Fatal("non-idempotent result")
		}
		if cmd.Prompt == "hold" {
			if final.Status != "cancelled" || strings.Contains(final.Output, "late") || slot != 1 && final.Output != "first" {
				c.t.Fatal("late or missing cancellation")
			}
			c.stats.Stopped++
		} else {
			if final.Status != "succeeded" || final.Output != "first last" {
				c.t.Fatal("bad final answer")
			}
			if slot == 4 {
				if final.RecallRoute != "reranked" {
					c.t.Fatal("local ranker bypassed")
				}
				c.stats.Rankings++
			}
			c.stats.Completed++
		}
		break
	}
	return finish()
}

func TestGatewaySoak(t *testing.T) {
	if os.Getenv("PA_SOAK_CYCLES") == "" {
		t.Skip("set PA_SOAK_CYCLES and PA_SOAK_INTERVAL_MS or use scripts/eval_soak.py")
	}
	steps, e1 := strconv.Atoi(os.Getenv("PA_SOAK_CYCLES"))
	period, e2 := strconv.Atoi(os.Getenv("PA_SOAK_INTERVAL_MS"))
	if e1 != nil || e2 != nil || steps < 8 || steps%8 != 0 || period < 1000 || period > 60000 || steps > 36000 || steps*period > 36000000 {
		t.Fatal("invalid soak bounds")
	}
	dir := t.TempDir()
	path := filepath.Join(dir, "isolated.sqlite")
	db, err := storage.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	provider := soakModel{}
	if os.Getenv("PA_SOAK_FOCUSED") == "1" {
		provider.focus = &soakFocusProbe{}
	}
	rt := harness.NewLive(db, provider, []string{soakChat})
	defer rt.Close()
	jobs, err := scheduler.NewLocal(db.DB, provider, []string{soakChat})
	if err != nil {
		t.Fatal(err)
	}
	defer jobs.Close()
	shutdown, stop := context.WithCancel(t.Context())
	api, code := New(shutdown, db, rt)
	api.RegisterAnalysis(jobs)
	server := httptest.NewTLSServer(api)
	defer server.Close()
	defer stop()
	c := soakClient{t: t, server: server, image: testJPEG(t, 512)}
	trace := os.Getenv("PA_SOAK_PHASES") == "1"
	if trace {
		c.now = benchclock.New()
	}
	c.interrupts = os.Getenv("PA_SOAK_SIGNALS") == "1"
	replacements := []float64{}
	if value := os.Getenv("PA_SOAK_REPLACE_EVERY"); value != "" {
		every, err := strconv.Atoi(value)
		if err != nil || every < 8 || every > steps || every%8 != 0 {
			t.Fatal("invalid fault interval")
		}
		c.afterImageText = func(count int) {
			if count%every == 0 {
				started := time.Now()
				var origin int64
				if trace {
					origin = int64(c.now())
				}
				replaceTestConnection(t, db)
				us := time.Since(started).Microseconds()
				if trace {
					us = int64(c.now()) - origin
				}
				replacements = append(replacements, float64(us)/1000)
			}
		}
	}
	defer func() {
		for _, ws := range c.sockets {
			if ws != nil {
				ws.CloseNow()
			}
		}
	}()
	ctx, cancel := context.WithTimeout(t.Context(), 15*time.Second)
	defer cancel()
	var pair struct{ Token string }
	c.request(ctx, "POST", "/v1/pairings/claim", map[string]string{"name": "synthetic", "code": code}, 201, &pair)
	c.token = pair.Token
	if provider.focus != nil {
		c.seedFocus(ctx, provider.focus)
	}
	for _, note := range []string{"最早去南门", "备用去西门", "有红茶", "可以散步", "可以停车", "午后休息"} {
		c.request(ctx, "POST", "/v2/memories", map[string]string{"text": "茶园 " + note}, 200, nil)
	}
	for i := range c.sockets {
		c.connect(ctx, i, 0)
	}
	if os.Getenv("PA_SOAK_RESEARCH") == "1" {
		if !c.interrupts {
			t.Fatal("research requires the authenticated control stream")
		}
		var info struct {
			Assistant struct {
				ID     string `json:"device_id"`
				Events bool   `json:"research_events"`
			}
		}
		c.request(ctx, "GET", "/v1/info", nil, 200, &info)
		if info.Assistant.ID == "" || !info.Assistant.Events {
			t.Fatal("missing research capability")
		}
		c.research = &soakResearch{store: jobs.Goals, owner: info.Assistant.ID}
		c.watchResearch(ctx)
	}
	start := time.Now()
	window := max(8, (300000/period)/8*8)
	var samples []float64
	for i := range steps {
		if wait := time.Until(start.Add(time.Duration(i*period) * time.Millisecond)); wait > 0 {
			time.Sleep(wait)
		}
		var phases map[string]int64
		if trace {
			phases = make(map[string]int64)
		}
		samples = append(samples, c.cycle(i, phases))
		if trace {
			// Emit one short record per iteration so go test -json never
			// splits a large aggregate across multiple output events.
			report, _ := json.Marshal([]any{i + 1, phases})
			t.Logf("PA_PHASES %s", report)
		}
		if (i+1)%window == 0 || i == 7 || i == steps-1 {
			var records, events int
			if db.DB.QueryRow("SELECT count(*) FROM records").Scan(&records) != nil ||
				db.DB.QueryRow("SELECT count(*) FROM events").Scan(&events) != nil ||
				records != c.stats.Retries || events != c.stats.Events {
				t.Fatal("storage totals diverged")
			}
			runtime.GC()
			var memory runtime.MemStats
			runtime.ReadMemStats(&memory)
			var bytes int64
			files, err := os.ReadDir(dir)
			if err != nil {
				t.Fatal(err)
			}
			for _, file := range files {
				info, err := file.Info()
				if err != nil {
					t.Fatal(err)
				}
				bytes += info.Size()
			}
			slices.Sort(samples)
			sample := map[string]any{"id": "soak", "elapsed_s": int(time.Since(start).Seconds()), "counts": c.stats,
				"goroutines": runtime.NumGoroutine(), "heap_bytes": memory.HeapAlloc, "db_bytes": bytes, "db_connections": db.DB.Stats().OpenConnections,
				"n": len(samples), "p95_ms": samples[(len(samples)*95-1)/100], "max_ms": samples[len(samples)-1]}
			if c.afterImageText != nil {
				sample["replacements_ms"] = replacements
			}
			if c.interrupts {
				sample["signals_sent"] = c.sent
			}
			if f := c.focus; f != nil {
				if f.probe.calls.Load() != int64(f.hits+f.empty) || f.item.Archived {
					t.Fatal("extra focused model call or missing restore")
				}
				sample["focused"] = f.counts()
			}
			if r := c.research; r != nil {
				sample["research"] = map[string]int{"starts": r.starts, "completions": r.completions, "withdrawals": r.withdrawals}
			}
			report, _ := json.Marshal(sample)
			t.Logf("PA_EVAL %s", report)
			samples = samples[:0]
			replacements = replacements[:0]
		}
	}
	var check string
	if err = db.DB.QueryRow("PRAGMA integrity_check").Scan(&check); err != nil || check != "ok" {
		t.Fatal("failed integrity check", err)
	}
	ctx2, release := context.WithTimeout(t.Context(), 10*time.Second)
	defer release()
	c.request(ctx2, "POST", "/v2/device/revoke", map[string]bool{"confirm": true}, 200, nil)
	c.request(ctx2, "GET", "/v1/snapshot", nil, 401, nil)
	for _, ws := range c.sockets {
		if _, _, err := ws.Read(ctx2); err == nil || ctx2.Err() != nil {
			t.Fatal("existing session not closed on revocation")
		}
	}
}
