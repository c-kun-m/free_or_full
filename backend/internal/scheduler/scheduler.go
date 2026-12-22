// Package scheduler serializes manual and scheduled analysis per paired device.
package scheduler

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"regexp"
	"slices"
	"strings"
	"sync"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/goals"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/persona"
	"phoneassistant/internal/research"
	"phoneassistant/internal/storage"
)

type Job struct {
	RequestID string `json:"request_id"`
	Category  string `json:"category"`
	Scenario  string `json:"scenario,omitempty"`
	Note      string `json:"note,omitempty"`
	Version   int    `json:"version,omitempty"`
}
type Result struct {
	Job
	Started        int64  `json:"started_ms,omitempty"`
	Ended          int64  `json:"ended_ms,omitempty"`
	SourceCount    int    `json:"source_count,omitempty"`
	PersonaVersion int    `json:"persona_version,omitempty"`
	AskedView      bool   `json:"asked_view,omitempty"`
	ID             string `json:"id"`
	Model          string `json:"model"`
	Policy         int    `json:"policy_version"`
	Status         string `json:"status"`
	Reason         string `json:"reason,omitempty"`
	Output         string `json:"output,omitempty"`
	Scheduled      bool   `json:"scheduled,omitempty"`
}
type active struct {
	goal   bool
	id     string
	cancel context.CancelFunc
}
type Library interface {
	Search(context.Context, string) ([]research.Hit, error)
}
type Scheduler struct {
	library  Library
	tools    *research.Registry
	db       *sql.DB
	provider harness.Provider
	demo     bool
	Ledger   *budget.Ledger
	Memory   *memory.Store
	Goals    *goals.Store
	Persona  *persona.Store
	now      func() time.Time
	mu       sync.Mutex
	running  map[string]active
	stopped  bool
	wake     chan struct{}
	wg       sync.WaitGroup
}

func New(db *sql.DB) (*Scheduler, error) {
	return open(db, harness.DemoModel{}, []string{budget.Economy, budget.Research}, true, budget.HostLimits{}, nil)
}

func NewLocal(db *sql.DB, provider harness.Provider, models []string) (*Scheduler, error) {
	return NewConfigured(db, provider, models, budget.HostLimits{}, nil)
}
func NewConfigured(db *sql.DB, provider harness.Provider, models []string, limits budget.HostLimits, lib Library, tools ...research.Tool) (*Scheduler, error) {
	if limits.Library != (lib != nil) {
		return nil, budget.Invalid
	}
	for _, id := range models {
		if id != Extractive && !strings.HasPrefix(id, "ollama/") {
			return nil, budget.Invalid
		}
	}
	if limits.Paid() || limits.USDModels != "" {
		if _, ok := provider.(harness.MeteredProvider); !ok {
			return nil, budget.Invalid
		}
		models = slices.Clone(models)
		if limits.Paid() {
			models = append(models, budget.Flash)
		}
		models = append(models, limits.USDModelIDs()...)
	}
	reg, err := research.Register(tools...)
	if err != nil {
		return nil, err
	}
	registered := map[string]string{}
	for _, spec := range reg.Specs() {
		registered[spec.ID] = spec.Target
	}
	if registered[goals.Web] != limits.Target(goals.Web) || registered[goals.Codex] != limits.Target(goals.Codex) {
		return nil, budget.Invalid
	}
	scheduler, err := open(db, provider, models, false, limits, lib)
	if err != nil {
		return nil, err
	}
	scheduler.tools = reg
	return scheduler, nil
}

func open(db *sql.DB, provider harness.Provider, models []string, demo bool, limits budget.HostLimits, lib Library) (*Scheduler, error) {
	ledger, err := budget.OpenLimited(db, time.Now, models, limits)
	if err != nil {
		return nil, err
	}
	// Keep the S2 table name for compatibility with existing demo databases.
	_, err = db.Exec(`CREATE TABLE IF NOT EXISTS demo_jobs(
        id TEXT PRIMARY KEY,owner TEXT NOT NULL REFERENCES devices(id),
        request TEXT NOT NULL,body TEXT NOT NULL,state TEXT NOT NULL,UNIQUE(owner,request)
    );
    UPDATE demo_jobs SET state='interrupted' WHERE state='running'`)
	if err != nil {
		return nil, err
	}
	mem, err := memory.Open(db)
	if err != nil {
		return nil, err
	}
	if err = mem.EnableCapture(); err != nil {
		return nil, err
	}
	plans, err := goals.Open(db)
	if err != nil {
		return nil, err
	}
	profile, err := persona.Open(db)
	if err != nil {
		return nil, err
	}
	return &Scheduler{Persona: profile, db: db, library: lib, provider: provider, demo: demo, Ledger: ledger, Memory: mem, Goals: plans, now: time.Now, running: map[string]active{}, wake: make(chan struct{}, 1)}, nil
}

// StopDevice is called after the credential is durably revoked. Future
// budget checks, source selection, and automatic goals all check that flag.
func (d *Scheduler) StopDevice(owner string) {
	d.mu.Lock()
	defer d.mu.Unlock()
	if job, ok := d.running[owner]; ok {
		job.cancel()
	}
}

func (d *Scheduler) Close() {
	d.mu.Lock()
	d.stopped = true
	for _, a := range d.running {
		a.cancel()
	}
	d.mu.Unlock()
	d.wg.Wait()
}

func load(row *sql.Row) (Result, error) {
	var b []byte
	var state string
	var result Result
	if err := row.Scan(&b, &state); err != nil {
		return result, err
	}
	if err := json.Unmarshal(b, &result); err != nil {
		return result, err
	}
	result.Status = state
	return result, nil
}

func (d *Scheduler) Get(owner, id string) (Result, error) {
	return load(d.db.QueryRow("SELECT body,state FROM demo_jobs WHERE owner=? AND id=?", owner, id))
}

func (d *Scheduler) Latest(owner string) (*Result, error) {
	r, err := load(d.db.QueryRow("SELECT body,state FROM demo_jobs WHERE owner=? ORDER BY rowid DESC LIMIT 1", owner))
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	return &r, err
}

func (d *Scheduler) Configure(owner string, p budget.Policy) (budget.Policy, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	next, err := d.Ledger.Save(owner, p)
	if err == nil {
		d.Wake()
		// Changes invalidate every outstanding permission, including model choice.
		if a, ok := d.running[owner]; ok {
			a.cancel()
		}
	}
	return next, err
}

func (d *Scheduler) Cancel(owner, id string) (Result, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	r, err := d.Get(owner, id)
	if err != nil {
		return r, err
	}
	if a, ok := d.running[owner]; ok && a.id == id {
		a.cancel()
		r.Status = "cancel_requested"
	}
	return r, nil
}

var validID = regexp.MustCompile("^[A-Za-z0-9_-]{1,100}$")
var prompts = map[string]string{"single": "模拟分析完成", "tool": "demo:clock", "wait": "hold"}

var instructions = map[string]string{
	"memory":     "从以下笔记中整理值得记住的事实和偏好，区分明确事实和猜测。只生成草稿。",
	"reflection": "根据以下记录做一次简短复盘，列出进展、困惑和一个可行的下一步。只生成草稿。",
	"research":   "为以下问题整理已有线索、未确认的假设与待查资料。没有联网，不要编造来源。只生成研究提纲。",
}

func (d *Scheduler) Start(owner string, job Job) (Result, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var zero Result
	prompt, ok := prompts[job.Scenario]
	if d.demo {
		ok = ok && job.Note == "" && job.Version == 0
	} else {
		prompt, ok = instructions[job.Category]
		ok = ok && job.Scenario == "" && len(job.Note) <= 16000 && strings.TrimSpace(job.Note) != "" && job.Version > 0
		prompt += "\n\n" + job.Note
	}
	if !ok || !validID.MatchString(job.RequestID) || strings.HasPrefix(job.RequestID, "dream-") {
		return zero, budget.Invalid
	}
	return d.startLocked(owner, job, prompt, nil)
}

func (d *Scheduler) startLocked(owner string, job Job, prompt string, sources []memory.Source) (Result, error) {
	var zero Result
	old, err := load(d.db.QueryRow("SELECT body,state FROM demo_jobs WHERE owner=? AND request=?", owner, job.RequestID))
	if err == nil {
		if old.Job != job {
			return zero, budget.Conflict
		}
		return old, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return zero, err
	}
	if _, ok := d.running[owner]; ok || d.stopped {
		return zero, harness.ErrBusy
	}
	p, err := d.Ledger.Policy(owner)
	if err != nil {
		return zero, err
	}
	if (!d.demo || sources != nil) && p.Version != job.Version {
		return zero, budget.Conflict
	}
	route, ok := p.Routes[job.Category]
	if !ok {
		return zero, budget.Invalid
	}
	if sources != nil && (!p.DreamEnabled || !p.Enabled || p.Paused || route.Limit == 0) {
		return zero, budget.Conflict
	}
	r := Result{Job: job, Scheduled: sources != nil, ID: storage.ID(), Model: route.Model, Policy: p.Version, Status: "running", Started: d.now().UnixMilli(), SourceCount: len(sources)}
	if r.Scheduled {
		style, err := d.Persona.Settings(owner)
		if err != nil {
			return zero, err
		}
		if style.Enabled {
			r.PersonaVersion = style.Version
			if style.Opinions && !d.demo && r.Model != Extractive && (r.Category == "research" || r.Category == "reflection") {
				prompt += persona.OpinionPrompt
				r.AskedView = true
			}
		}
	}
	if !p.Enabled || p.Paused {
		r.Status = "blocked"
		r.Reason = "disabled"
	}
	raw, err := json.Marshal(r)
	if err != nil {
		return zero, err
	}
	tx, err := d.db.Begin()
	if err != nil {
		return zero, err
	}
	defer tx.Rollback()
	_, err = tx.Exec("INSERT INTO demo_jobs(id,owner,request,body,state) VALUES(?,?,?,?,?)", r.ID, owner, job.RequestID, string(raw), r.Status)
	if err == nil && r.Scheduled {
		err = memory.Claim(tx, owner, r.ID, sources)
	}
	if err == nil {
		err = tx.Commit()
	}
	if err != nil || r.Status != "running" {
		return r, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(p.RunSeconds)*time.Second)
	d.running[owner] = active{id: r.ID, cancel: cancel}
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		defer cancel()
		d.execute(ctx, owner, p, r, prompt, sources)
	}()
	return r, nil
}

func (d *Scheduler) execute(ctx context.Context, owner string, p budget.Policy, r Result, prompt string, sources []memory.Source) {
	output, err := d.generate(ctx, owner, p, r, prompt, sources, false)
	d.mu.Lock()
	defer d.mu.Unlock()
	defer delete(d.running, owner)
	if r.Scheduled {
		defer d.Wake()
	}
	var limit budget.Limit
	allowed, authErr := d.Memory.Eligible(owner)
	switch {
	case !allowed || authErr != nil:
		r.Status = "cancelled"
	case errors.Is(err, budget.Limit("cost_unknown")):
		r.Status = "failed"
		r.Reason = "cost_unknown"
	case errors.Is(ctx.Err(), context.DeadlineExceeded) || errors.Is(err, context.DeadlineExceeded):
		r.Status = "blocked"
		r.Reason = "time"
	case ctx.Err() != nil:
		r.Status = "cancelled"
	case errors.Is(err, errLibrary):
		r.Status = "failed"
		r.Reason = "library_error"
	case errors.As(err, &limit):
		r.Status = "blocked"
		r.Reason = string(limit)
	case err != nil:
		r.Status = "failed"
		r.Reason = "execution_error"
	default:
		r.Status = "succeeded"
		r.Output = output
	}
	r.Ended = d.now().UnixMilli()
	err = d.finish(owner, r, p, sources)
	if err != nil {
		log.Print("analysis completion: ", err)
	}
}
