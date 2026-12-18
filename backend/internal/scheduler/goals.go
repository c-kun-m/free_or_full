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
)

var errResearchOff = &harness.Fault{Code: 409, Message: "请在模型与用量中启用研究类别和对应模型，并刷新目标。"}
var errGoalTool = &harness.Fault{Code: 409, Message: "此研究方式未获授权，请检查电脑的工具设置和每日次数。"}

func (d *Scheduler) NewGoal(owner string, in goals.Input) (goals.Goal, error) {
	return d.Goals.Create(owner, in, d.now())
}

func (d *Scheduler) goalRoute(g goals.Goal, p budget.Policy, automatic bool) error {
	route := p.Routes["research"]
	if !p.Enabled || p.Paused || automatic && !p.DreamEnabled || route.Limit == 0 || p.ModelLimits[route.Model] == 0 {
		return errResearchOff
	}
	switch g.Method {
	case goals.Outline:
	case goals.Library:
		if d.library == nil || p.LibraryDaily < 1 || route.Model == budget.Flash {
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
		model = p.Routes["research"].Model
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
	if g.Policy != p.Version || g.Model != p.Routes["research"].Model || d.goalRoute(g, p, true) != nil {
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
	next, err := d.Goals.Claim(owner, g, day, p.Routes["research"].Model, p.Version, now)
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
		switch limit {
		case "daily", "weekly", "model", "category", "library_daily", "host_daily", "host_monthly", "cost_daily", "cost_monthly", "per_run":
			return string(limit), true
		}
		return string(limit), false
	case errors.Is(err, context.Canceled), errors.Is(err, budget.Conflict):
		return "interrupted", false
	case errors.Is(err, context.DeadlineExceeded):
		return "timeout", false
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
	next, err := d.Goals.Claim(owner, v, "", p.Routes["research"].Model, p.Version, now)
	return next, err == nil, err
}

func (d *Scheduler) goalStep(ctx context.Context, owner string, p budget.Policy, g goals.Goal, s goals.Step) (string, []goals.Reference, error) {
	if g.Method != goals.Library {
		p.LibraryDaily = 0
	}
	r := Result{Job: Job{Category: "research", Note: s.Question}, ID: s.Run, Model: s.Model, Policy: p.Version, Scheduled: true}
	prompt := fmt.Sprintf("%s\n目标：%s\n完成条件：%s\n当前问题：%s\n请只回答当前步骤，区分事实和不确定项。", instructions["research"], g.Title, g.Criterion, s.Question)
	if d.demo || s.Model == Extractive {
		prompt = s.Question
	}
	out, err := d.generate(ctx, owner, p, r, prompt, nil)
	return out, nil, err
}
