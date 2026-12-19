package gateway

import (
	"bytes"
	"context"
	"database/sql/driver"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/storage"
)

const (
	crashImagePath = "/v2/image-chats"
	crashMarker    = "synthetic-only-camera-location-for-wal-check"
)

type crashProvider struct {
	calls   atomic.Int32
	started chan struct{}
}

func (*crashProvider) VisionModels() []string { return []string{"ollama/crash-test"} }
func (p *crashProvider) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	p.calls.Add(1)
	if len(in.ImageJPEG) == 0 || bytes.Contains(in.ImageJPEG, []byte(crashMarker)) {
		return harness.Response{}, harness.ErrInvalid
	}
	if in.Prompt != "等待首字" {
		if err := emit("第一段"); err != nil {
			return harness.Response{}, err
		}
	}
	p.started <- struct{}{}
	<-ctx.Done()
	_ = emit("迟到的内容")
	return harness.Response{}, ctx.Err()
}

func crashServer(t *testing.T, path string) (*client, string, *crashProvider, func()) {
	t.Helper()
	db, err := storage.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	p := &crashProvider{started: make(chan struct{}, 4)}
	rt := harness.NewLive(db, p, p.VisionModels())
	api, code := New(t.Context(), db, rt)
	return &client{t: t, api: api}, code, p, func() {
		rt.Close()
		if err := db.DB.Close(); err != nil {
			t.Fatal(err)
		}
	}
}

func crashImage(t *testing.T, prompt string) harness.ImageRequest {
	return harness.ImageRequest{RequestID: "photo-pending", ModelID: "ollama/crash-test", Prompt: prompt,
		JPEG: append(testJPEG(t, 48), strings.Repeat(crashMarker, 10)...)}
}

func crashBook() map[string][]storage.BookOperation {
	return map[string][]storage.BookOperation{"operations": {{
		Request: "83C821C8-98B1-4AFF-87DA-9937B14D7E3B", ID: "9AC71E62-0356-415D-A26D-FC84E996AB2B",
		Kind: "expense", Action: "put", Entry: &storage.ExpenseBody{Title: "合成确认付款", Category: "餐饮",
			Occurred: 1735689600123, Source: "import", Currency: "CNY", Fen: 4250, Zone: 480},
	}}}
}

// Only the parent test receives this receipt, through a private pipe.
type beforeCrash struct {
	Token           string
	Stopped, Active storage.Record
	Receipts        []storage.Receipt
	Events          []storage.Event
}

// The subprocess exits with an open transaction, a streaming provider and
// dirty pages. No deferred cleanup, graceful cancellation or checkpoint.
func TestGatewayCrashWriter(t *testing.T) {
	if os.Getenv("PA_TEST_CRASH_WRITER") != "1" {
		t.Skip("child process only")
	}
	var prompt string
	if json.NewDecoder(os.Stdin).Decode(&prompt) != nil || (prompt != "等待首字" && prompt != "已有文字") {
		t.Fatal("missing stage")
	}
	const file = "interrupted.sqlite"
	if _, err := os.Lstat(file); !os.IsNotExist(err) {
		t.Fatal("expected a new isolated database")
	}
	c, code, p, _ := crashServer(t, file)
	c.pair(code)
	proof := beforeCrash{Token: c.token}
	c.call("POST", "/v2/operations", crashBook(), 200, &proof)
	c.call("POST", "/v2/chat-stops", map[string]string{"request_id": "stop-ahead"}, 200, nil)

	start := func(req harness.ImageRequest, rec *storage.Record) {
		c.call("POST", crashImagePath, req, 202, rec)
		select {
		case <-p.started:
		case <-time.After(3 * time.Second):
			t.Fatal("model did not enter generation")
		}
		if req.Prompt != "等待首字" {
			deadline := time.Now().Add(3 * time.Second)
			for rec.Output == "" && time.Now().Before(deadline) {
				time.Sleep(10 * time.Millisecond)
				c.call("GET", "/v1/chats/"+rec.ID, nil, 200, rec)
			}
			if rec.Output != "第一段" {
				t.Fatal("expected durable partial answer")
			}
		}
		if rec.Status != "running" {
			t.Fatal("generation finished too soon")
		}
	}
	stopped := crashImage(t, "手动停止")
	stopped.RequestID = "photo-stopped"
	start(stopped, &proof.Stopped)
	if os.Getenv("PA_TEST_CRASH_CONNECTION") == "replace" {
		// Exercise a new physical connection between persisting the first
		// image answer and acknowledging its cancellation. The second image
		// will be interrupted by the actual process exit below.
		replaceTestConnection(t, c.api.db)
	}
	c.call("POST", "/v1/chats/"+proof.Stopped.ID+"/cancel", nil, 200, &proof.Stopped)
	start(crashImage(t, prompt), &proof.Active)
	c.call("GET", "/v1/events/history", nil, 200, &proof)
	db := c.api.db.DB
	if _, err := db.Exec("PRAGMA cache_size=4"); err != nil {
		t.Fatal(err)
	}
	tx, err := db.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := tx.Exec("UPDATE expense_heads SET body=NULL; UPDATE records SET body=zeroblob(196608)"); err != nil {
		t.Fatal(err)
	}
	if err := json.NewEncoder(os.Stdout).Encode(proof); err != nil {
		t.Fatal("receipt failed")
	}
	os.Exit(73)
}

func replaceTestConnection(t *testing.T, store *storage.Store) {
	t.Helper()
	ctx, cancel := context.WithTimeout(t.Context(), 4*time.Second)
	defer cancel()
	conn, err := store.DB.Conn(ctx)
	if err != nil {
		t.Fatal(err)
	}
	err = conn.Raw(func(any) error { return driver.ErrBadConn })
	_ = conn.Close()
	if !errors.Is(err, driver.ErrBadConn) {
		t.Fatal("connection not replaced")
	}
	for _, setting := range []struct{ key, want string }{
		{"journal_mode", "wal"}, {"synchronous", "2"}, {"locking_mode", "exclusive"}, {"foreign_keys", "1"},
	} {
		var value string
		if err := store.DB.QueryRowContext(ctx, "PRAGMA "+setting.key).Scan(&value); err != nil || value != setting.want {
			t.Fatal("connection changed persistence settings", setting.key, err)
		}
	}
}

func TestAbruptImageRestart(t *testing.T) {
	testAbruptRestart(t, "original")
}

func TestAbruptRestartAfterConnectionFault(t *testing.T) {
	testAbruptRestart(t, "replace")
}

func testAbruptRestart(t *testing.T, connection string) {
	t.Helper()
	for _, prompt := range []string{"等待首字", "已有文字"} {
		t.Run(prompt, func(t *testing.T) {
			dir := t.TempDir()
			exe, err := os.Executable()
			if err != nil {
				t.Fatal(err)
			}
			ctx, cancel := context.WithTimeout(t.Context(), 30*time.Second)
			defer cancel()
			child := exec.CommandContext(ctx, exe, "-test.run=^TestGatewayCrashWriter$")
			child.Dir = dir
			child.Env = append(os.Environ(), "PA_TEST_CRASH_WRITER=1", "PA_TEST_CRASH_CONNECTION="+connection)
			data, _ := json.Marshal(prompt)
			child.Stdin = bytes.NewReader(data)
			raw, err := child.Output()
			var exited *exec.ExitError
			var proof beforeCrash
			if !errors.As(err, &exited) || exited.ExitCode() != 73 || json.Unmarshal(raw, &proof) != nil ||
				len(proof.Token) < 32 || len(proof.Receipts) != 1 || proof.Receipts[0].Seq != 1 ||
				proof.Stopped.Status != "cancelled" || proof.Active.Status != "running" ||
				(prompt == "等待首字") != (proof.Active.Output == "") || len(proof.Events) != proof.Stopped.Version+proof.Active.Version {
				t.Fatalf("crash process did not reach the expected boundary (%v)", err)
			}
			path := filepath.Join(dir, "interrupted.sqlite")
			img := crashImage(t, prompt)
			for _, file := range []string{path, path + "-wal"} {
				b, err := os.ReadFile(file)
				if err != nil || len(b) < 32 {
					t.Fatal("missing unclean database", err)
				}
				for _, forbidden := range [][]byte{
					[]byte(proof.Token), []byte(crashMarker), img.JPEG[:64],
					[]byte(base64.StdEncoding.EncodeToString(img.JPEG)[:64]),
				} {
					if bytes.Contains(b, forbidden) {
						t.Fatal("attachment or raw credential persisted")
					}
				}
			}
			// Reopening twice must produce exactly one recovery event.
			var recovered storage.Event
			for round := range 2 {
				func() {
					c, _, p, close := crashServer(t, path)
					defer close()
					c.token = proof.Token
					var integrity string
					if err := c.api.db.DB.QueryRow("PRAGMA integrity_check").Scan(&integrity); err != nil || integrity != "ok" {
						t.Fatal("failed SQLite integrity check", err)
					}
					var ack struct{ Receipts []storage.Receipt }
					c.call("POST", "/v2/operations", crashBook(), 200, &ack)
					var page storage.ExpensePage
					c.call("GET", "/v2/changes?after=0", nil, 200, &page)
					if len(ack.Receipts) != 1 || ack.Receipts[0] != proof.Receipts[0] || len(page.Changes) != 1 ||
						page.Cursor != 1 || page.Changes[0].Entry == nil || page.Changes[0].Entry.Fen != 4250 {
						t.Fatal("lost or duplicated expense")
					}
					for _, before := range []storage.Record{proof.Stopped, proof.Active} {
						req := crashImage(t, before.Prompt)
						req.RequestID = before.RequestID
						var got storage.Record
						c.call("POST", crashImagePath, req, 202, &got)
						want := before.Version
						if before.Status == "running" {
							want++
						}
						if got.Chat == nil || !got.Temporary || !got.HasImage || got.Status != "cancelled" || got.ID != before.ID ||
							got.Version != want || got.Output != before.Output || (got.Error != nil) != (before.Status == "running") {
							t.Fatal("recovery changed a visible answer or retried a stopped request")
						}
						req.JPEG = append(req.JPEG, 'x')
						c.call("POST", crashImagePath, req, 409, nil)
					}
					early := img
					early.RequestID = "stop-ahead"
					c.call("POST", crashImagePath, early, 409, nil)
					var replay struct{ Events []storage.Event }
					c.call("GET", "/v1/events/history", nil, 200, &replay)
					if len(replay.Events) != len(proof.Events)+1 {
						t.Fatal("wrong terminal event count")
					}
					for i, e := range proof.Events {
						if replay.Events[i] != e {
							t.Fatal("pre-crash replay changed")
						}
					}
					last := replay.Events[len(proof.Events)]
					if last.Seq != int64(len(replay.Events)) || last.Payload.ChatID != proof.Active.ID ||
						last.Payload.Version != proof.Active.Version+1 || last.Payload.Status != "cancelled" ||
						round > 0 && recovered != last || p.calls.Load() != 0 {
						t.Fatal("unexpected recovery or model access")
					}
					recovered = last
					if round == 1 {
						c.call("POST", "/v2/device/revoke", map[string]bool{"confirm": true}, 200, nil)
					}
				}()
			}
			c, _, _, close := crashServer(t, path)
			defer close()
			c.token = proof.Token
			c.call("GET", "/v1/snapshot", nil, 401, nil)
		})
	}
}
