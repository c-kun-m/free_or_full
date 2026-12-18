package gateway

import (
	"path/filepath"
	"phoneassistant/internal/storage"
	"testing"
)

func TestExpenseAuthRestartAndStaleWrite(t *testing.T) {
	dir := filepath.Join(t.TempDir(), "ledger.sqlite")
	c, code, stop := service(t, dir)
	op := storage.BookOperation{
		Request: "67BD8442-D9BC-4A75-A6CD-783E74308800", Kind: "expense", Action: "put",
		ID:    "18DBD139-C564-4A98-921B-0500256A3AB1",
		Entry: &storage.ExpenseBody{Title: "晚饭", Fen: 2550, Currency: "CNY", Category: "餐饮", Source: "manual", Zone: 480, Occurred: 1735689600123}}
	payload := map[string]any{"operations": []storage.BookOperation{op}}
	c.call("POST", "/v2/operations", payload, 401, nil)
	c.pair(code)
	c.call("POST", "/v2/operations", payload, 200, nil)
	stop()
	next, code, close := service(t, dir)
	defer close()
	next.token = c.token
	var ack struct{ Receipts []storage.Receipt }
	next.call("POST", "/v2/operations", payload, 200, &ack)
	if len(ack.Receipts) != 1 || ack.Receipts[0].Seq != 1 {
		t.Fatal(ack)
	}
	var p storage.ExpensePage
	next.call("GET", "/v2/changes?after=0", nil, 200, &p)
	if p.Cursor != 1 || len(p.Changes) != 1 || p.Changes[0].Entry.Fen != 2550 {
		t.Fatal(p)
	}
	next.call("GET", "/v2/changes?after=abc", nil, 400, nil)
	next.call("POST", "/v2/changes", map[string]int{"after": 2}, 409, nil)
	op.Entry.Fen = 2800
	next.call("POST", "/v2/operations", payload, 409, nil)
	next.pair(code)
	next.call("GET", "/v2/changes", nil, 200, &p)
	if p.Cursor != 0 || len(p.Changes) != 0 {
		t.Fatal(p)
	}
}
