package gateway

import (
	"errors"
	"net/http"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/scheduler"
)

func (a *API) RegisterAnalysis(d *scheduler.Scheduler) {
	a.stopBackground = d.StopDevice
	a.libraryIndex = d.HasLibraryIndex()
	a.registerMemory(d)
	a.registerIndex()
	a.registerGoals(d)
	a.rt.UsePersona(d.Persona)
	a.registerCompanion(d)
	a.route("GET /v2/models", func(w http.ResponseWriter, r *http.Request, owner string) error {
		send(w, 200, map[string]any{"demo": a.rt.Demo(), "models": d.Ledger.Models(), "chat_models": a.rt.ChatModels(), "host": d.Ledger.Host(), "price": d.Ledger.Price(), "usd": d.Ledger.USD()})
		return nil
	})
	if len(d.Ledger.Models()) == 0 {
		return
	}
	a.route("GET /v2/background/policy", func(w http.ResponseWriter, r *http.Request, owner string) error {
		p, err := d.Ledger.Policy(owner)
		return reply(w, 200, p, err)
	})
	a.route("PUT /v2/background/policy", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var p budget.Policy
		if !decode(r, &p) {
			return harness.ErrInvalid
		}
		next, err := d.Configure(owner, p)
		return reply(w, 200, next, policyError(err))
	})
	a.route("GET /v2/background/presets", func(w http.ResponseWriter, r *http.Request, owner string) error {
		presets := map[string]budget.Policy{}
		for _, name := range []string{"off", "light", "standard", "deep"} {
			presets[name], _ = d.Ledger.Preset(name)
		}
		send(w, 200, presets)
		return nil
	})
	for _, verb := range []string{"pause", "resume"} {
		a.route("POST /v2/background/"+verb, func(w http.ResponseWriter, r *http.Request, owner string) error {
			var change struct {
				Version *int `json:"version"`
			}
			if !decode(r, &change) || change.Version == nil {
				return harness.ErrInvalid
			}
			p, err := d.Ledger.Policy(owner)
			if err != nil {
				return err
			}
			if *change.Version != p.Version {
				return harness.ErrConflict
			}
			if p.Paused != (verb == "pause") {
				p.Paused = verb == "pause"
				p, err = d.Configure(owner, p)
			}
			return reply(w, 200, p, policyError(err))
		})
	}
	a.route("GET /v2/usage", func(w http.ResponseWriter, r *http.Request, owner string) error {
		u, err := d.Ledger.Usage(owner)
		return reply(w, 200, u, err)
	})
	a.route("GET /v2/runs/latest", func(w http.ResponseWriter, r *http.Request, owner string) error {
		latest, err := d.Latest(owner)
		return reply(w, 200, map[string]any{"run": latest}, err)
	})
	path := "POST /v2/runs"
	if a.rt.Demo() {
		path = "POST /v2/demo/runs"
	}
	a.route(path, func(w http.ResponseWriter, r *http.Request, owner string) error {
		var job scheduler.Job
		if !decode(r, &job) {
			return harness.ErrInvalid
		}
		result, err := d.Start(owner, job)
		return reply(w, 202, result, policyError(err))
	})
	a.route("GET /v2/runs/{id}", func(w http.ResponseWriter, r *http.Request, owner string) error {
		result, err := d.Get(owner, r.PathValue("id"))
		return reply(w, 200, result, err)
	})
	a.route("POST /v2/runs/{id}/commands", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var cmd struct {
			Action string `json:"action"`
		}
		if !decode(r, &cmd) || cmd.Action != "cancel" {
			return harness.ErrInvalid
		}
		result, err := d.Cancel(owner, r.PathValue("id"))
		return reply(w, 200, result, err)
	})
}

func policyError(err error) error {
	switch {
	case errors.Is(err, budget.Invalid):
		return harness.ErrInvalid
	case errors.Is(err, budget.Conflict):
		return harness.ErrConflict
	default:
		return err
	}
}
