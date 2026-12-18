package gateway

import (
	"errors"
	"net/http"
	"time"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/persona"
	"phoneassistant/internal/scheduler"
)

func personaError(err error) error {
	switch {
	case errors.Is(err, persona.Invalid):
		return harness.ErrInvalid
	case errors.Is(err, persona.Conflict):
		return &harness.Fault{Code: 409, Message: "管家设置或建议已经更新，请刷新后再试。"}
	default:
		return err
	}
}

func (a *API) registerCompanion(d *scheduler.Scheduler) {
	a.route("GET /v2/dreams/report", func(w http.ResponseWriter, r *http.Request, owner string) error {
		summary, err := d.Report(owner)
		return reply(w, 200, summary, err)
	})
	a.route("POST /v2/dreams/advance", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var cmd scheduler.Advance
		if !decode(r, &cmd) {
			return harness.ErrInvalid
		}
		run, err := d.Advance(owner, cmd)
		return reply(w, 202, run, policyError(err))
	})
	a.route("GET /v2/persona", func(w http.ResponseWriter, r *http.Request, owner string) error {
		state, err := d.Persona.Get(owner, time.Now())
		return reply(w, 200, state, personaError(err))
	})
	a.route("PUT /v2/persona", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var c persona.Settings
		if !decode(r, &c) {
			return harness.ErrInvalid
		}
		state, err := d.Persona.Save(owner, c, time.Now())
		return reply(w, 200, state, personaError(err))
	})
	a.route("POST /v2/persona/commands", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var c persona.Command
		if !decode(r, &c) {
			return harness.ErrInvalid
		}
		state, err := d.Persona.Change(owner, c, time.Now())
		return reply(w, 200, state, personaError(err))
	})
}
