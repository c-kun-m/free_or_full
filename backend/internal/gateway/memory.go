package gateway

import (
	"errors"
	"net/http"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/scheduler"
)

func memoryError(err error) error {
	switch {
	case errors.Is(err, memory.Invalid):
		return &harness.Fault{Code: 400, Message: "请检查输入长度、类别和内容，勿加入密钥或凭证"}
	case errors.Is(err, memory.Conflict):
		return &harness.Fault{Code: 409, Message: "记录已变化，请刷新后重试"}
	default:
		return err
	}
}

func (a *API) registerMemory(d *scheduler.Scheduler) {
	a.route("GET /v2/memories", func(w http.ResponseWriter, r *http.Request, owner string) error {
		items, err := d.Memory.List(owner, r.URL.Query().Get("q"))
		return reply(w, 200, items, memoryError(err))
	})
	for _, path := range []string{"POST /v2/memories", "PUT /v2/memories/{id}"} {
		a.route(path, func(w http.ResponseWriter, r *http.Request, owner string) error {
			var edit memory.Edit
			if !decode(r, &edit) {
				return harness.ErrInvalid
			}
			item, err := d.Memory.Save(owner, r.PathValue("id"), edit)
			return reply(w, 200, item, memoryError(err))
		})
	}
	a.route("POST /v2/dreams/sources", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var note memory.Note
		if !decode(r, &note) {
			return harness.ErrInvalid
		}
		src, err := d.Memory.Enqueue(owner, note)
		if err == nil {
			d.Wake()
		}
		return reply(w, 202, src, memoryError(err))
	})
	for _, path := range []string{"GET /v2/dreams/sources", "GET /v2/runs/{id}/sources"} {
		a.route(path, func(w http.ResponseWriter, r *http.Request, owner string) error {
			sources, err := d.Memory.Sources(owner, r.PathValue("id"))
			return reply(w, 200, sources, memoryError(err))
		})
	}
	for _, path := range []string{"memories", "dreams/sources"} {
		a.route("POST /v2/"+path+"/{id}/commands", func(w http.ResponseWriter, r *http.Request, owner string) error {
			var cmd struct {
				Action string `json:"action"`
			}
			if !decode(r, &cmd) {
				return harness.ErrInvalid
			}
			var err error
			switch {
			case cmd.Action == "delete":
				err = d.Remove(owner, r.PathValue("id"), path == "dreams/sources")
			case cmd.Action == "retry" && path == "dreams/sources":
				err = d.Memory.Retry(owner, r.PathValue("id"))
			default:
				return harness.ErrInvalid
			}
			return reply(w, 200, map[string]bool{"accepted": true}, memoryError(err))
		})
	}
}
