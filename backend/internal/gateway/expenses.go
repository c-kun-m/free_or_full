package gateway

import (
	"errors"
	"net/http"
	"strconv"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/storage"
)

func expenseProblem(err error) error {
	switch {
	case errors.Is(err, storage.ErrExpenseInvalid):
		return &harness.Fault{Code: 400, Message: "请核对账本操作、金额和时间。"}
	case errors.Is(err, storage.ErrExpenseConflict):
		return &harness.Fault{Code: 409, Message: "账本版本已变更，请同步后核对。"}
	}
	return err
}

func (a *API) registerBook() {
	a.route("POST /v2/operations", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var input struct {
			Operations []storage.BookOperation `json:"operations"`
		}
		if !decode(r, &input) {
			return harness.ErrInvalid
		}
		receipts, err := a.db.ApplyExpenses(owner, input.Operations)
		return reply(w, 200, map[string]any{"receipts": receipts}, expenseProblem(err))
	})
	changes := func(w http.ResponseWriter, r *http.Request, owner string) error {
		var input struct {
			After int64 `json:"after"`
		}
		if r.Method == http.MethodPost {
			if !decode(r, &input) {
				return harness.ErrInvalid
			}
		} else if raw := r.URL.Query().Get("after"); raw != "" {
			n, err := strconv.ParseInt(raw, 10, 64)
			if err != nil {
				return harness.ErrInvalid
			}
			input.After = n
		}
		page, err := a.db.ExpenseChanges(owner, input.After)
		return reply(w, 200, page, expenseProblem(err))
	}
	a.route("GET /v2/changes", changes)
	a.route("POST /v2/changes", changes)
}
