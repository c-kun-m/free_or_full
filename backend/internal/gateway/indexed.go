package gateway

import (
	"context"
	"errors"
	"net/http"
	"time"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
	"phoneassistant/internal/retrieval"
)

const indexBuildRoute = "POST /v2/memory-index/build"

func indexError(err error) error {
	switch {
	case errors.Is(err, retrieval.ErrChanged), errors.Is(err, memory.Conflict):
		return &harness.Fault{Code: 409, Message: "记忆或索引已变化，请刷新后重试。"}
	case errors.Is(err, memory.ErrIndexFull):
		return &harness.Fault{Code: 409, Message: "可检索片段超过上限，请先归档部分记忆。"}
	case errors.Is(err, memory.ErrBuilding):
		return &harness.Fault{Code: 409, Message: "电脑正在建索引，请稍后再试。"}
	case errors.Is(err, retrieval.ErrUnavailable), errors.Is(err, retrieval.ErrVector):
		return &harness.Fault{Code: 503, Message: "电脑上的检索模型暂时不可用，请检查本机配置。"}
	case errors.Is(err, context.DeadlineExceeded), errors.Is(err, context.Canceled):
		return &harness.Fault{Code: 408, Message: "索引操作已中断，请刷新进度。"}
	}
	return memoryError(err)
}

func (a *API) registerIndex() {
	index := a.rt.MemoryIndex()
	a.route("GET /v2/memory-index", func(w http.ResponseWriter, r *http.Request, owner string) error {
		s, err := index.Status(r.Context(), owner)
		return reply(w, 200, s, indexError(err))
	})
	type consent struct {
		Snapshot string `json:"snapshot"`
	}
	a.route("POST /v2/memory-index/clear", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var cmd consent
		if !decode(r, &cmd) {
			return harness.ErrInvalid
		}
		s, err := index.Clear(r.Context(), owner, cmd.Snapshot)
		return reply(w, 200, s, indexError(err))
	})
	a.route(indexBuildRoute, func(w http.ResponseWriter, r *http.Request, owner string) error {
		// Do not hold a device read lock across local inference. Revocation
		// cancels the work, and its database trigger also erases the vectors.
		_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(25 * time.Second))
		var cmd consent
		if !decode(r, &cmd) {
			return harness.ErrInvalid
		}
		g := a.guard(owner)
		ctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		stop := context.AfterFunc(g.ctx, cancel)
		defer stop()
		s, err := index.Build(ctx, owner, cmd.Snapshot)
		g.mu.RLock()
		defer g.mu.RUnlock()
		if g.revoked {
			return &harness.Fault{Code: 401, Message: "设备已解绑"}
		}
		return reply(w, 200, s, indexError(err))
	})
	a.route("GET /v2/memory-index/sources/{id}", func(w http.ResponseWriter, r *http.Request, owner string) error {
		rec, err := a.db.Get(owner, "chat", r.PathValue("id"))
		if err != nil {
			return err
		}
		if rec.Chat == nil || rec.Status != "succeeded" || rec.MemoryIndex == "" || !rec.UseMemory || rec.Temporary || len(rec.RecallSources) == 0 {
			return harness.ErrInvalid
		}
		texts, err := index.Sources(r.Context(), owner, rec.MemoryIndex, rec.RecallSources)
		return reply(w, 200, texts, indexError(err))
	})
}
