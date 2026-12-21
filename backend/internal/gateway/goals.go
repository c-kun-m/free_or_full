package gateway

import (
	"errors"
	"net/http"
	"time"

	"phoneassistant/internal/goals"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/scheduler"
)

func goalError(err error) error {
	switch {
	case errors.Is(err, goals.Invalid):
		return &harness.Fault{Code: 400, Message: "请检查目标、步骤和期限，勿输入凭据。"}
	case errors.Is(err, goals.Duplicate):
		return &harness.Fault{Code: 409, Message: "已有同名目标，请继续原目标或使用其他名称。"}
	case errors.Is(err, goals.Conflict):
		return &harness.Fault{Code: 409, Message: "目标或授权已变更，请刷新后重试。"}
	default:
		return policyError(err)
	}
}

func (a *API) registerGoals(d *scheduler.Scheduler) {
	a.watchResults = d.Goals.SubscribeResults
	a.route("GET /v2/tools", func(w http.ResponseWriter, r *http.Request, owner string) error {
		send(w, 200, d.ToolSpecs())
		return nil
	})
	a.route("GET /v2/goals", func(w http.ResponseWriter, r *http.Request, owner string) error {
		list, err := d.Goals.List(owner)
		return reply(w, 200, list, goalError(err))
	})
	a.route("GET /v2/goals/results", func(w http.ResponseWriter, r *http.Request, owner string) error {
		items, err := d.Goals.RecentResults(r.Context(), owner, time.Now())
		w.Header().Set("Cache-Control", "no-store")
		return reply(w, 200, items, goalError(err))
	})
	a.route("GET /v2/goals/{id}", func(w http.ResponseWriter, r *http.Request, owner string) error {
		g, err := d.Goals.Get(owner, r.PathValue("id"))
		return reply(w, 200, g, goalError(err))
	})
	a.route("POST /v2/goals", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var input goals.Input
		if !decode(r, &input) {
			return harness.ErrInvalid
		}
		g, err := d.NewGoal(owner, input)
		return reply(w, 200, g, goalError(err))
	})
	a.route("POST /v2/goals/{id}/commands", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var cmd goals.Command
		if !decode(r, &cmd) {
			return harness.ErrInvalid
		}
		g, err := d.GoalCommand(owner, r.PathValue("id"), cmd)
		if cmd.Action == "delete" {
			return reply(w, 200, map[string]bool{"accepted": true}, goalError(err))
		}
		return reply(w, 200, g, goalError(err))
	})
}
