package storage

import (
	"errors"
	"fmt"
	"path/filepath"
	"sync"
	"sync/atomic"
	"testing"
)

func bookFixture(t testing.TB) *Store {
	t.Helper()
	s, err := Open(filepath.Join(t.TempDir(), "book.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { s.DB.Close() })
	if _, err = s.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('one','one',x'01'),('two','two',x'02')"); err != nil {
		t.Fatal(err)
	}
	return s
}
func key(n int) string { return fmt.Sprintf("DF0B5F51-AFC5-4ED8-9D39-%012d", n) }
func op(n int) BookOperation {
	return BookOperation{ID: key(n), Request: key(n + 10000), Kind: "expense", Action: "put",
		Entry: &ExpenseBody{Title: "午饭", Fen: 3800, Category: "餐饮", Currency: "CNY", Occurred: 1735689600123, Zone: 480, Source: "command"}}
}
func TestExpenseLostReplyCorrectionAndDeletion(t *testing.T) {
	s := bookFixture(t)
	first := op(1)
	first.Entry.Fen = 2500
	receipt, err := s.ApplyExpenses("one", []BookOperation{first})
	if err != nil {
		t.Fatal(err)
	}
	second := op(1)
	second.Request = key(2)
	second.Base = 1
	second.Entry.Fen = 2800
	rs, err := s.ApplyExpenses("one", []BookOperation{first, second})
	if err != nil || len(rs) != 2 || rs[0] != receipt[0] || rs[1].Seq != 2 || rs[1].Version != 2 {
		t.Fatal(rs, err)
	}
	for _, id := range []int64{0, 1} {
		page, err := s.ExpenseChanges("one", id)
		if err != nil || len(page.Changes) != 1 || page.Cursor != 2 || page.Changes[0].Entry.Fen != 2800 {
			t.Fatal(page, err)
		}
		if id == 0 {
			t.Logf(`PA_EVAL {"id":"S01","stage":"correction","rows":%d,"initial_fen":%d,"final_fen":%d,"retry_same_receipt":%t}`, len(page.Changes), first.Entry.Fen, page.Changes[0].Entry.Fen, rs[0] == receipt[0])
		}
	}
	first.Entry.Fen = 199
	if _, err = s.ApplyExpenses("one", []BookOperation{first}); err != ErrExpenseConflict {
		t.Fatal(err)
	}
	if _, err = s.ApplyExpenses("two", []BookOperation{first}); err != nil {
		t.Fatal("wrong tenant", err)
	}
	del := BookOperation{ID: first.ID, Request: key(3), Kind: "expense", Base: 2, Action: "delete"}
	if _, err = s.ApplyExpenses("one", []BookOperation{del}); err != nil {
		t.Fatal(err)
	}
	if _, err = s.ApplyExpenses("one", []BookOperation{second}); err != nil {
		t.Fatal("retry must return original receipt")
	}
	page, err := s.ExpenseChanges("one", 0)
	if err != nil || len(page.Changes) != 1 || !page.Changes[0].Deleted || page.Changes[0].Entry != nil || page.Cursor != 3 {
		t.Fatal(page, err)
	}
	t.Logf(`PA_EVAL {"id":"S01","stage":"tombstone","deleted":%t,"cursor":%d}`, page.Changes[0].Deleted, page.Cursor)
	other, err := s.ExpenseChanges("two", 0)
	if err != nil || len(other.Changes) != 1 || other.Changes[0].Entry.Fen != 199 || other.Cursor != 1 {
		t.Fatal(other, err)
	}
}
func TestExpenseBatchRollbackInvalidAndStale(t *testing.T) {
	s := bookFixture(t)
	for i := range 6 {
		x := op(2)
		expected := ErrExpenseInvalid
		switch i {
		case 0:
			x.Entry.Fen = -1
		case 1:
			x.Entry.Currency = "USD"
		case 2:
			x.Kind = "agenda"
		case 3:
			x.Base = 8
			expected = ErrExpenseConflict
		case 4:
			x.Entry.Title = "bad\nvalue"
		case 5:
			x.Entry.Category = "today"
		}
		if _, err := s.ApplyExpenses("one", []BookOperation{op(1), x}); !errors.Is(err, expected) {
			t.Fatal(i, err)
		}
		page, err := s.ExpenseChanges("one", 0)
		if err != nil || len(page.Changes) != 0 || page.Cursor != 0 {
			t.Fatal(page, err)
		}
	}
	for _, batch := range [][]BookOperation{nil, make([]BookOperation, 26)} {
		if _, err := s.ApplyExpenses("one", batch); err != ErrExpenseInvalid {
			t.Fatal(err)
		}
	}
	if _, err := s.ExpenseChanges("one", 1); err != ErrExpenseConflict {
		t.Fatal(err)
	}
}
func TestExpenseConcurrentEditsAndCursor(t *testing.T) {
	s := bookFixture(t)
	var ok atomic.Int32
	var wg sync.WaitGroup
	for i := range 20 {
		wg.Go(func() {
			x := op(1000)
			x.Request = key(i)
			x.Entry.Fen = int64(i) + 1
			if _, err := s.ApplyExpenses("one", []BookOperation{x}); err == nil {
				ok.Add(1)
			} else if err != ErrExpenseConflict {
				t.Error(err)
			}
		})
	}
	wg.Wait()
	if ok.Load() != 1 {
		t.Fatal(ok.Load())
	}
	for page := range 5 {
		var batch []BookOperation
		for i := range 25 {
			batch = append(batch, op(25*page+i))
		}
		if _, err := s.ApplyExpenses("one", batch); err != nil {
			t.Fatal(err)
		}
	}
	a, err := s.ExpenseChanges("one", 0)
	if err != nil || len(a.Changes) != 100 || !a.More || a.Cursor != 100 {
		t.Fatal(a.Cursor, err)
	}
	x := op(1000)
	x.Request = key(700)
	x.Base = 1
	if _, err = s.ApplyExpenses("one", []BookOperation{x}); err != nil {
		t.Fatal(err)
	}
	b, err := s.ExpenseChanges("one", a.Cursor)
	if err != nil || len(b.Changes) != 27 || b.More || b.Cursor != 127 || b.Changes[26].ID != x.ID {
		t.Fatal(b.Cursor, err)
	}
}
