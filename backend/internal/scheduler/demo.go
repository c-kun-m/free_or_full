// Package scheduler hosts the bounded, manual S2 simulation. There is no
// periodic trigger or external model here. Restart does not replay any job.
package scheduler

import (
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"regexp"
	"sync"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/storage"
)

type Job struct {
	RequestID string `json:"request_id"`
	Category  string `json:"category"`
	Scenario  string `json:"scenario"`
}
type Result struct {
	Job
	ID     string `json:"id"`
	Model  string `json:"model"`
	Policy int    `json:"policy_version"`
	Status string `json:"status"`
	Reason string `json:"reason,omitempty"`
	Output string `json:"output,omitempty"`
}
type active struct {
	id     string
	cancel context.CancelFunc
}
type Demo struct {
	db      *sql.DB
	Ledger  *budget.Ledger
	mu      sync.Mutex
	running map[string]active
	stopped bool
	wg      sync.WaitGroup
}

func New(db *sql.DB) (*Demo, error) {
	ledger, err := budget.Open(db, time.Now)
	if err != nil {
		return nil, err
	}
	_, err = db.Exec(`CREATE TABLE IF NOT EXISTS demo_jobs(
        id TEXT PRIMARY KEY,owner TEXT NOT NULL REFERENCES devices(id),
        request TEXT NOT NULL,body TEXT NOT NULL,state TEXT NOT NULL,UNIQUE(owner,request)
    );
    UPDATE demo_jobs SET state='interrupted' WHERE state='running'`)
	if err != nil {
		return nil, err
	}
	return &Demo{db: db, Ledger: ledger, running: map[string]active{}}, nil
}
func (d *Demo) Close() {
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

func (d *Demo) Get(owner, id string) (Result, error) {
	return load(d.db.QueryRow("SELECT body,state FROM demo_jobs WHERE owner=? AND id=?", owner, id))
}

func (d *Demo) Configure(owner string, p budget.Policy) (budget.Policy, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	next, err := d.Ledger.Save(owner, p)
	if err == nil {
		// Changes invalidate every outstanding permission, including model choice.
		if a, ok := d.running[owner]; ok {
			a.cancel()
		}
	}
	return next, err
}

func (d *Demo) Cancel(owner, id string) (Result, error) {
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

func (d *Demo) Start(owner string, job Job) (Result, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var zero Result
	prompt, ok := prompts[job.Scenario]
	if !ok || !validID.MatchString(job.RequestID) {
		return zero, budget.Invalid
	}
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
	route, ok := p.Routes[job.Category]
	if !ok {
		return zero, budget.Invalid
	}
	r := Result{Job: job, ID: storage.ID(), Model: route.Model, Policy: p.Version, Status: "running"}
	if !p.Enabled || p.Paused {
		r.Status = "blocked"
		r.Reason = "disabled"
	}
	raw, err := json.Marshal(r)
	if err != nil {
		return zero, err
	}
	_, err = d.db.Exec("INSERT INTO demo_jobs(id,owner,request,body,state) VALUES(?,?,?,?,?)", r.ID, owner, job.RequestID, string(raw), r.Status)
	if err != nil || r.Status != "running" {
		return r, err
	}
	ctx, cancel := context.WithTimeout(context.Background(), time.Duration(p.RunSeconds)*time.Second)
	d.running[owner] = active{r.ID, cancel}
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		defer cancel()
		d.execute(ctx, owner, p, r, prompt)
	}()
	return r, nil
}

func (d *Demo) execute(ctx context.Context, owner string, p budget.Policy, r Result, prompt string) {
	attempt := func(ctx context.Context, call func(context.Context) error) error {
		req := budget.Request{Owner: owner, Run: r.ID, ID: storage.ID(), Lane: r.Category, Model: r.Model, Version: r.Policy}
		limit, err := d.Ledger.Reserve(req)
		if err != nil {
			return err
		}
		child, cancel := context.WithTimeout(ctx, limit)
		defer cancel()
		start := time.Now()
		if err = child.Err(); err == nil {
			err = call(child)
		}
		if e := d.Ledger.Settle(req, time.Since(start)); e != nil {
			return e
		}
		return err
	}
	var output string
	err := harness.Loop(ctx, harness.DemoModel{}, harness.Input{Model: r.Model, Prompt: prompt}, p.PerRun+1, attempt, func(part string) error {
		output += part
		return nil
	})
	d.mu.Lock()
	defer d.mu.Unlock()
	defer delete(d.running, owner)
	var limit budget.Limit
	switch {
	case errors.Is(ctx.Err(), context.DeadlineExceeded) || errors.Is(err, context.DeadlineExceeded):
		r.Status = "blocked"
		r.Reason = "time"
	case ctx.Err() != nil:
		r.Status = "cancelled"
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
	raw, err := json.Marshal(r)
	if err == nil {
		_, err = d.db.Exec("UPDATE demo_jobs SET body=?,state=? WHERE id=? AND owner=?", string(raw), r.Status, r.ID, owner)
	}
	if err != nil {
		log.Print("demo completion: ", err)
	}
}
