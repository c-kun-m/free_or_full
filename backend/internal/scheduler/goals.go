package scheduler

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"log"
	"time"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/goals"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/research"
	"phoneassistant/internal/storage"
)

var errResearchOff = &harness.Fault{Code: 409, Message: "请在模型与用量中启用研究类别和对应模型，并刷新目标。"}
var errGoalTool = &harness.Fault{Code: 409, Message: "此研究方式未获授权，请检查电脑的工具设置和每日次数。"}

func (d *Scheduler) NewGoal(owner string, in goals.Input) (goals.Goal, error) {
	return d.Goals.Create(owner, in, d.now())
}

func (d *Scheduler) ToolSpecs() []research.Spec { return d.tools.Specs() }

type indexedLibrary interface {
	HasIndex() bool
	SearchIndexed(context.Context, string) (research.IndexedResult, error)
}

func (d *Scheduler) HasLibraryIndex() bool {
	lib, ok := d.library.(indexedLibrary)
	return ok && lib.HasIndex()
}

func goalModel(g goals.Goal, p budget.Policy) string {
	if g.Method == goals.Web || g.Method == goals.Codex {
		return p.Target(g.Method)
	}
	return p.Routes["research"].Model
}

func (d *Scheduler) goalRoute(g goals.Goal, p budget.Policy, automatic bool) error {
	route := p.Routes["research"]
	if !p.Enabled || p.Paused || automatic && !p.DreamEnabled || route.Limit == 0 {
		return errResearchOff
	}
	if g.Method == goals.Web || g.Method == goals.Codex {
		for _, step := range g.Steps[g.Completed:] {
			if err := d.tools.Validate(g.Method, p.Target(g.Method), step.Question); err != nil {
				if errors.Is(err, research.ErrPrivate) {
					return &harness.Fault{Code: 400, Message: "问题可能含个人信息或不支持的链接，请改写后再授权。"}
				}
				return errGoalTool
			}
		}
		return nil
	}
	if p.ModelLimits[route.Model] == 0 {
		return errResearchOff
	}
	switch g.Method {
	case goals.Outline:
	case goals.Library, goals.HybridLibrary:
		if g.Method == goals.HybridLibrary && !d.HasLibraryIndex() {
			return errGoalTool
		}
		if d.library == nil || p.LibraryDaily < 1 || budget.PaidModel(route.Model) {
			return errGoalTool
		}
	default:
		return errGoalTool
	}
	return nil
}

// Goal actions, policy updates, source removal, and commit of the next
// checkpoint are serialized. No task can restart itself after revocation.
func (d *Scheduler) GoalCommand(owner, id string, c goals.Command) (goals.Goal, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var zero goals.Goal
	if d.stopped {
		return zero, harness.ErrBusy
	}
	if c.Action == "delete" {
		if err := d.Goals.Delete(owner, id, c.Version); err != nil {
			return zero, err
		}
		d.stopGoalLocked(owner, id)
		return goals.Goal{ID: id, Version: c.Version + 1, State: "deleted"}, nil
	}
	g, err := d.Goals.Get(owner, id)
	if err != nil {
		return zero, err
	}
	if g.Version != c.Version {
		return zero, goals.Conflict
	}
	var model string
	if c.Action == "arm" || c.Action == "run" {
		p, err := d.Ledger.Policy(owner)
		if err != nil {
			return zero, err
		}
		if p.Version != c.Policy {
			return zero, goals.Conflict
		}
		if err = d.goalRoute(g, p, c.Action == "arm"); err != nil {
			return zero, err
		}
		if c.Action == "run" {
			return d.startGoalLocked(owner, g, p, "", d.now())
		}
		model = goalModel(g, p)
	}
	now := d.now()
	next, err := d.Goals.Mutate(owner, id, now, func(v *goals.Goal) error { return v.Change(c, now, model) })
	if err == nil {
		if c.Action == "pause" || c.Action == "cancel" {
			d.stopGoalLocked(owner, id)
		}
		if c.Action == "arm" {
			d.Wake()
		}
	}
	return next, err
}
func (d *Scheduler) stopGoalLocked(owner, id string) {
	if a, ok := d.running[owner]; ok && a.id == id {
		a.cancel()
	}
}

func (d *Scheduler) dueGoal(owner string, at time.Time) error {
	d.mu.Lock()
	defer d.mu.Unlock()
	if _, busy := d.running[owner]; busy || d.stopped {
		return nil
	}
	p, err := d.Ledger.Policy(owner)
	if err != nil {
		return err
	}
	if !p.Enabled || p.Paused || !p.DreamEnabled {
		return nil
	}
	day, err := window(at, p.DreamAt)
	if err != nil || day == "" {
		return err
	}
	g, err := d.Goals.Due(owner, day, at)
	if errors.Is(err, sql.ErrNoRows) {
		return nil
	}
	if err != nil {
		return err
	}
	if g.Policy != p.Version || g.Model != goalModel(g, p) || d.goalRoute(g, p, true) != nil {
		_, err = d.Goals.Mutate(owner, g.ID, at, func(v *goals.Goal) error {
			if e := v.Change(goals.Command{Action: "disarm", Version: g.Version}, at, ""); e != nil {
				return e
			}
			v.Reason = "policy_changed"
			return nil
		})
		return err
	}
	_, err = d.startGoalLocked(owner, g, p, day, at)
	return err
}
func (d *Scheduler) startGoalLocked(owner string, g goals.Goal, p budget.Policy, day string, now time.Time) (goals.Goal, error) {
	if _, busy := d.running[owner]; busy || d.stopped {
		return goals.Goal{}, harness.ErrBusy
	}
	next, err := d.Goals.Claim(owner, g, day, goalModel(g, p), p.Version, now)
	if err != nil {
		return goals.Goal{}, err
	}
	remaining := time.UnixMilli(next.Expires).Sub(now)
	ctx, cancel := context.WithTimeout(context.Background(), min(time.Duration(p.RunSeconds)*time.Second, remaining))
	d.running[owner] = active{goal: true, id: g.ID, cancel: cancel}
	d.wg.Add(1)
	go func() {
		defer d.wg.Done()
		defer cancel()
		defer func() {
			d.mu.Lock()
			delete(d.running, owner)
			d.mu.Unlock()
			d.Wake()
		}()
		d.runGoal(ctx, owner, p, next, day)
	}()
	return next, nil
}

func goalFailure(err error) (string, bool) {
	if err == nil {
		return "", false
	}
	var limit budget.Limit
	switch {
	case errors.As(err, &limit):
		return string(limit), limit.WaitForQuota()
	case errors.Is(err, context.Canceled), errors.Is(err, budget.Conflict):
		return "interrupted", false
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout", false
	case errors.Is(err, research.ErrNoEvidence):
		return "no_evidence", false
	case errors.Is(err, research.ErrDenied), errors.Is(err, research.ErrPrivate):
		return "tool_denied", false
	case errors.Is(err, research.ErrBadReport), errors.Is(err, research.ErrLimit):
		return "invalid_result", false
	case errors.Is(err, research.ErrUnavailable):
		return "tool_error", false
	case errors.Is(err, errLibrary):
		return "library_error", false
	default:
		return "execution_error", false
	}
}

func (d *Scheduler) runGoal(ctx context.Context, owner string, p budget.Policy, g goals.Goal, day string) {
	for i := 0; i < p.PerRun; i++ {
		s, ok := g.Next()
		if !ok {
			return
		}
		result, refs, err := d.goalStep(ctx, owner, p, g, s)
		next, more, e := d.checkpoint(ctx, owner, p, g, s, result, refs, err, i+1 < p.PerRun, day)
		if e != nil {
			if !errors.Is(e, sql.ErrNoRows) && !errors.Is(e, goals.Conflict) {
				log.Print("goal checkpoint failed: ", e)
			}
			return
		}
		if !more {
			return
		}
		g = next
	}
}

func (d *Scheduler) checkpoint(ctx context.Context, owner string, p budget.Policy, g goals.Goal, s goals.Step,
	result string, refs []goals.Reference, execErr error, more bool, day string) (goals.Goal, bool, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	now := d.now()
	if ctx.Err() != nil && !errors.Is(execErr, budget.Limit("cost_unknown")) {
		execErr = ctx.Err()
	}
	eligible, err := d.Memory.Eligible(owner)
	if err != nil || !eligible || d.stopped {
		execErr = context.Canceled
	}
	reason, delayed := goalFailure(execErr)
	v, err := d.Goals.Mutate(owner, g.ID, now, func(v *goals.Goal) error {
		return v.Finish(s.Run, result, refs, reason, delayed, now)
	})
	if err != nil || !more || reason != "" || v.State != "ready" || ctx.Err() != nil {
		return v, false, err
	}
	if day != "" && (!v.Automatic || v.Policy != p.Version) {
		return v, false, nil
	}
	// All following steps share the original run's wall-clock deadline and
	// per-run step cap. The persisted window prevents another automatic start.
	next, err := d.Goals.Claim(owner, v, "", goalModel(v, p), p.Version, now)
	return next, err == nil, err
}

func (d *Scheduler) goalStep(ctx context.Context, owner string, p budget.Policy, g goals.Goal, s goals.Step) (string, []goals.Reference, error) {
	if g.Method == goals.Web || g.Method == goals.Codex {
		return d.askTool(ctx, owner, p, g, s)
	}
	if g.Method != goals.Library && g.Method != goals.HybridLibrary {
		p.LibraryDaily = 0
	}
	r := Result{Job: Job{Category: "research", Note: s.Question}, ID: s.Run, Model: s.Model, Policy: p.Version, Scheduled: true}
	prompt := fmt.Sprintf("%s\n目标：%s\n完成条件：%s\n当前问题：%s\n请只回答当前步骤，区分事实和不确定项。", instructions["research"], g.Title, g.Criterion, s.Question)
	if d.demo || s.Model == Extractive {
		prompt = s.Question
	}
	out, err := d.generate(ctx, owner, p, r, prompt, nil, g.Method == goals.HybridLibrary)
	return out, nil, err
}

// One bounded external operation per step, with no fallback model. Inputs
// exclude the goal title, criteria, other steps, drafts, memories and chats.
func (d *Scheduler) askTool(ctx context.Context, owner string, p budget.Policy, g goals.Goal, s goals.Step) (string, []goals.Reference, error) {
	if err := ctx.Err(); err != nil {
		return "", nil, err
	}
	if err := d.tools.Validate(g.Method, s.Model, s.Question); err != nil {
		return "", nil, err
	}
	req := budget.Request{Owner: owner, ID: storage.ID(), Run: s.Run, Version: p.Version, Lane: "research", Model: s.Model}
	left, err := d.Ledger.Reserve(req)
	if err != nil {
		return "", nil, err
	}
	child, cancel := context.WithTimeout(ctx, left)
	defer cancel()
	start := time.Now()
	err = d.Ledger.Check(req)
	if err == nil {
		err = child.Err()
	}
	if err != nil {
		if e := d.Ledger.Release(req); e != nil {
			return "", nil, e
		}
		return "", nil, err
	}
	report, err := d.tools.Call(child, g.Method, s.Model, s.Question)
	if e := d.Ledger.Settle(req, time.Since(start)); e != nil {
		return "", nil, e
	}
	if child.Err() != nil {
		return "", nil, child.Err()
	}
	if err != nil {
		// Even a tool returning a quota-shaped error cannot cause a refund
		// or an automatic retry after dispatch.
		var limit budget.Limit
		if errors.As(err, &limit) {
			err = research.ErrUnavailable
		}
		return "", nil, err
	}
	return report.Text, report.Sources, nil
}
