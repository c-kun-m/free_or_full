// Package localrag runs the two fixed, offline CPU models behind one private
// stdin/stdout channel. The Go harness owns authorization, indexing and ranking.
package localrag

import (
	"bufio"
	"bytes"
	"context"
	"crypto/sha256"
	_ "embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"sync/atomic"
	"time"

	"phoneassistant/internal/retrieval"
)

//go:embed worker.py
var workerCode string

//go:embed manifest.json
var manifest []byte

var unavailable = retrieval.ErrUnavailable
var ErrSetup = errors.New("could not load offline retrieval models. Run scripts/setup_rag.py --check with the configured --rag-dir")

type Worker struct {
	gate     chan struct{}
	life     context.Context
	cancel   context.CancelFunc
	command  func() *exec.Cmd
	revision string
	child    *process
	closed   bool
}
type process struct {
	cmd           *exec.Cmd
	in            io.WriteCloser
	out           *bufio.Reader
	interruptible bool
}
type job struct {
	Mode  string   `json:"mode"`
	Texts []string `json:"texts"`
	Query string   `json:"query,omitempty"`
}
type response struct {
	Ready         bool        `json:"ready"`
	Interruptible bool        `json:"interruptible"`
	Failed        bool        `json:"failed"`
	Vectors       [][]float64 `json:"vectors"`
	Scores        []float64   `json:"scores"`
}

func Open(ctx context.Context, dir string) (*Worker, error) {
	if strings.TrimSpace(dir) == "" {
		return nil, ErrSetup
	}
	dir, err := filepath.Abs(dir)
	if err != nil || strings.HasPrefix(filepath.ToSlash(dir), "//") || filepath.Dir(dir) == dir {
		return nil, ErrSetup
	}
	python := filepath.Join(dir, "py", "bin", "python")
	if runtime.GOOS == "windows" {
		python = filepath.Join(dir, "py", "Scripts", "python.exe")
	}
	if fi, err := os.Stat(python); err != nil || !fi.Mode().IsRegular() {
		return nil, ErrSetup
	}
	factory := func() *exec.Cmd {
		// The operator chooses a trusted installation. Never use PATH, a
		// shell, a chat argument or a script from a research directory.
		cmd := exec.Command(python, "-I", "-B", "-u", "-X", "utf8", "-c", workerCode)
		cmd.Dir = dir
		cmd.Env = []string{"HOME=" + dir, "USERPROFILE=" + dir, "LANG=en_US.UTF-8", "TOKENIZERS_PARALLELISM=false",
			"OMP_NUM_THREADS=4", "OPENBLAS_NUM_THREADS=1", "HF_HUB_OFFLINE=1", "TRANSFORMERS_OFFLINE=1"}
		if runtime.GOOS == "windows" {
			root := os.Getenv("SystemRoot")
			cmd.Env = append(cmd.Env, "SystemRoot="+root, "PATH="+filepath.Join(root, "System32"))
		} else {
			cmd.Env = append(cmd.Env, "PATH=/usr/bin:/bin")
		}
		cmd.Stderr = io.Discard
		hideWorker(cmd)
		return cmd
	}
	var pins bytes.Buffer
	if json.Compact(&pins, manifest) != nil {
		return nil, ErrSetup
	}
	key := sha256.Sum256(pins.Bytes())
	w := &Worker{gate: make(chan struct{}, 1), command: factory, revision: hex.EncodeToString(key[:])}
	startup, cancel := context.WithTimeout(ctx, 25*time.Second)
	defer cancel()
	if err = w.start(startup); err != nil {
		w.stop()
		return nil, ErrSetup
	}
	w.life, w.cancel = context.WithCancel(ctx)
	return w, nil
}

func (w *Worker) ModelsForIndex() retrieval.Models {
	return retrieval.Models{Vector: "local/bge-small-zh-v1.5", Reranker: "local/bge-reranker-v2-m3-int8"}
}

func (w *Worker) Revision(ctx context.Context) (string, error) { return w.revision, ctx.Err() }

func (w *Worker) start(ctx context.Context) error {
	if w.child != nil {
		return nil
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	cmd := w.command()
	in, err := cmd.StdinPipe()
	if err != nil {
		return unavailable
	}
	out, err := cmd.StdoutPipe()
	if err != nil {
		in.Close()
		return unavailable
	}
	if err = cmd.Start(); err != nil {
		in.Close()
		out.Close()
		return unavailable
	}
	w.child = &process{cmd: cmd, in: in, out: bufio.NewReaderSize(out, 512<<10)}
	var pins bytes.Buffer
	if err = json.Compact(&pins, manifest); err != nil {
		w.stop()
		return unavailable
	}
	r, err := w.exchange(ctx, pins.Bytes())
	if err != nil || !r.Ready || r.Failed {
		w.stop()
		return unavailable
	}
	w.child.interruptible = r.Interruptible
	return nil
}

// Only the process this worker created is ever killed. A timeout cannot
// leave a late answer in the pipe to be consumed by the next device.
func (w *Worker) stop() {
	if p := w.child; p != nil {
		w.child = nil
		p.in.Close()
		_ = p.cmd.Process.Kill()
		_ = p.cmd.Wait()
	}
}

func (w *Worker) Close() error {
	w.cancel()
	w.gate <- struct{}{}
	defer func() { <-w.gate }()
	w.closed = true
	w.stop()
	return nil
}

// interrupt keeps the warm graphs only if the worker responds promptly.
// Called after a complete frame has been written. The gate remains held
// until the reply is drained AND this function returns, so a late control
// frame can never overtake the next job. Startup and shutdown always kill.
func (p *process) interrupt(cooperate bool, drained <-chan struct{}) (killed bool) {
	if cooperate {
		select {
		case <-drained:
			return false
		default:
		}
		// Also bound a blocked pipe write to a stalled worker.
		expired := make(chan struct{})
		watchdog := time.AfterFunc(125*time.Millisecond, func() {
			_ = p.cmd.Process.Kill()
			close(expired)
		})
		_, err := io.WriteString(p.in, "{\"cancel\":true}\n")
		if err == nil {
			<-drained
		}
		if !watchdog.Stop() {
			<-expired
			return true
		}
		if err == nil {
			return false
		}
	}
	_ = p.cmd.Process.Kill()
	return true
}

func (w *Worker) exchange(ctx context.Context, data []byte) (response, error) {
	p := w.child
	var sent atomic.Bool
	drained := make(chan struct{})
	done := make(chan bool, 1)
	stop := context.AfterFunc(ctx, func() {
		soft := p.interruptible && sent.Load() && w.life.Err() == nil
		done <- p.interrupt(soft, drained)
	})
	_, err := p.in.Write(append(data, '\n'))
	var result response
	if err == nil {
		sent.Store(true)
		var line []byte
		line, err = p.out.ReadSlice('\n')
		if err == nil {
			err = json.Unmarshal(line, &result)
		}
	}
	close(drained)
	if killed := !stop() && <-done; killed || err != nil {
		w.stop()
		err = unavailable
	}
	if ctx.Err() != nil {
		return response{}, ctx.Err()
	}
	if err != nil || result.Failed {
		return response{}, unavailable
	}
	return result, nil
}

func (w *Worker) call(ctx context.Context, revision string, input job, allowed func() bool) (response, error) {
	if revision != w.revision || allowed == nil || !retrieval.ValidBatch(input.Texts) {
		return response{}, unavailable
	}
	data, err := json.Marshal(input)
	if err != nil || len(data) >= 192<<10 {
		return response{}, unavailable
	}
	limited, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	stopShutdown := context.AfterFunc(w.life, cancel)
	defer stopShutdown()
	select {
	case w.gate <- struct{}{}:
		defer w.release()
	case <-limited.Done():
		return response{}, limited.Err()
	}
	if w.closed || w.life.Err() != nil || w.start(limited) != nil {
		return response{}, unavailable
	}
	if limited.Err() != nil {
		return response{}, limited.Err()
	}
	if !allowed() {
		return response{}, retrieval.ErrChanged
	}
	if limited.Err() != nil {
		return response{}, limited.Err()
	}
	return w.exchange(limited, data)
}

// Startup can exceed the interactive query budget. Warm one replacement
// after a broken pipe or hard cancellation, without replaying the failed job.
// Keep the gate until the fresh worker is ready or shutdown cancels it.
func (w *Worker) release() {
	if w.child != nil || w.closed || w.life.Err() != nil {
		<-w.gate
		return
	}
	go func() {
		defer func() { <-w.gate }()
		ctx, cancel := context.WithTimeout(w.life, 25*time.Second)
		defer cancel()
		_ = w.start(ctx)
	}()
}

func (w *Worker) Encode(ctx context.Context, rev string, texts []string, allowed func() bool) ([][]float64, error) {
	r, err := w.call(ctx, rev, job{Mode: "embed", Texts: texts}, allowed)
	if err != nil {
		return nil, err
	}
	if len(r.Vectors) != len(texts) || len(r.Scores) != 0 {
		return nil, unavailable
	}
	for _, v := range r.Vectors {
		if len(v) != 512 {
			return nil, unavailable
		}
	}
	return r.Vectors, nil
}

func (w *Worker) ScorePairs(ctx context.Context, rev, query string, texts []string, allowed func() bool) ([]float64, error) {
	if len(texts) > retrieval.PairLimit || !retrieval.ValidQuery(query) {
		return nil, unavailable
	}
	r, err := w.call(ctx, rev, job{Mode: "pairs", Texts: texts, Query: query}, allowed)
	if err != nil {
		return nil, err
	}
	if len(r.Scores) != len(texts) || len(r.Vectors) != 0 {
		return nil, unavailable
	}
	return r.Scores, nil
}
