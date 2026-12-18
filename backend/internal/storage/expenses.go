package storage

import (
	"bytes"
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"regexp"
	"slices"
	"strings"
	"unicode"
	"unicode/utf8"
)

// Only the current value is retained on the companion. Requests store their
// receipts and fingerprints, never copies of superseded or deleted expenses.
const bookSchema = `
CREATE TABLE IF NOT EXISTS expense_operations(
  owner TEXT NOT NULL REFERENCES devices(id), seq INTEGER NOT NULL,
  request TEXT NOT NULL, digest BLOB NOT NULL, item TEXT NOT NULL,
  revision INTEGER NOT NULL, deleted INTEGER NOT NULL,
  PRIMARY KEY(owner,request), UNIQUE(owner,seq)
) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS expense_heads(
  owner TEXT NOT NULL REFERENCES devices(id), item TEXT NOT NULL,
  revision INTEGER NOT NULL, seq INTEGER NOT NULL, request TEXT NOT NULL, body BLOB,
  PRIMARY KEY(owner,item)
) WITHOUT ROWID;
CREATE UNIQUE INDEX IF NOT EXISTS expense_changes ON expense_heads(owner,seq);
`

var (
	ErrExpenseInvalid  = errors.New("invalid expense operation")
	ErrExpenseConflict = errors.New("stale expense operation")
	bookUUID           = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
)

type ExpenseBody struct {
	Title    string `json:"title"`
	Fen      int64  `json:"fen"`
	Currency string `json:"currency"`
	Category string `json:"category"`
	Occurred int64  `json:"occurred_ms"`
	Zone     int    `json:"offset_minutes"`
	Source   string `json:"source"`
}

type BookOperation struct {
	Request string       `json:"request_id"`
	Kind    string       `json:"kind"`
	Action  string       `json:"action"`
	ID      string       `json:"id"`
	Base    int64        `json:"base_version"`
	Entry   *ExpenseBody `json:"entry,omitempty"`
}

type Receipt struct {
	Request string `json:"request_id"`
	Seq     int64  `json:"seq"`
	ID      string `json:"id"`
	Version int64  `json:"version"`
	Deleted bool   `json:"deleted"`
}

type ExpenseChange struct {
	Receipt
	Entry *ExpenseBody `json:"entry,omitempty"`
}

type ExpensePage struct {
	Changes []ExpenseChange `json:"changes"`
	Cursor  int64           `json:"cursor"`
	More    bool            `json:"more"`
}

func (op BookOperation) valid() bool {
	if !bookUUID.MatchString(op.ID) || !bookUUID.MatchString(op.Request) || op.Kind != "expense" || op.Base < 0 || op.Base > 1<<52 {
		return false
	}
	if op.Action == "delete" {
		return op.Entry == nil
	}
	e := op.Entry
	if op.Action != "put" || e == nil {
		return false
	}
	return strings.TrimSpace(e.Title) != "" && utf8.RuneCountInString(e.Title) <= 240 &&
		strings.IndexFunc(e.Title, unicode.IsControl) == -1 &&
		e.Currency == "CNY" && e.Fen >= 1 && e.Fen <= 9_999_999_999 &&
		e.Occurred >= -62_135_596_800_000 && e.Occurred < 253_402_300_800_000 &&
		e.Zone >= -840 && e.Zone <= 840 &&
		slices.Contains([]string{"manual", "command", "screenshot", "import"}, e.Source) &&
		slices.Contains([]string{"餐饮", "交通", "日用", "居住", "娱乐", "健康", "学习", "其他"}, e.Category)
}

// ApplyExpenses commits a batch with optimistic versions and exactly one
// receipt per operation. Replaying any prefix is safe after a lost response.
func (s *Store) ApplyExpenses(owner string, in []BookOperation) ([]Receipt, error) {
	if len(in) < 1 || len(in) > 25 {
		return nil, ErrExpenseInvalid
	}
	tx, err := s.DB.Begin()
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	var cursor int64
	if err = tx.QueryRow("SELECT coalesce(max(seq),0) FROM expense_operations WHERE owner=?", owner).Scan(&cursor); err != nil {
		return nil, err
	}
	receipts := make([]Receipt, 0, len(in))
	for _, op := range in {
		if !op.valid() {
			return nil, ErrExpenseInvalid
		}
		op.ID = strings.ToUpper(op.ID)
		op.Request = strings.ToUpper(op.Request)
		canonical, err := json.Marshal(op)
		if err != nil {
			return nil, err
		}
		hash := sha256.Sum256(canonical)
		r := Receipt{ID: op.ID, Request: op.Request, Version: op.Base + 1, Deleted: op.Action == "delete"}
		var digest []byte
		err = tx.QueryRow("SELECT seq,digest FROM expense_operations WHERE owner=? AND request=?", owner, op.Request).Scan(&r.Seq, &digest)
		if err == nil {
			if !bytes.Equal(digest, hash[:]) {
				return nil, ErrExpenseConflict
			}
			receipts = append(receipts, r)
			continue
		}
		if !errors.Is(err, sql.ErrNoRows) {
			return nil, err
		}
		var current int64
		err = tx.QueryRow("SELECT revision FROM expense_heads WHERE owner=? AND item=?", owner, r.ID).Scan(&current)
		if err != nil && !errors.Is(err, sql.ErrNoRows) {
			return nil, err
		}
		if op.Base != current {
			return nil, ErrExpenseConflict
		}
		var data any
		if !r.Deleted {
			raw, err := json.Marshal(op.Entry)
			if err != nil {
				return nil, err
			}
			data = raw
		}
		cursor++
		r.Seq = cursor
		if _, err = tx.Exec(`INSERT INTO expense_operations(owner,seq,request,digest,item,revision,deleted)
            VALUES(?,?,?,?,?,?,?)`, owner, r.Seq, r.Request, hash[:], r.ID, r.Version, r.Deleted); err != nil {
			return nil, err
		}
		if _, err = tx.Exec(`INSERT INTO expense_heads(owner,item,revision,seq,request,body) VALUES(?,?,?,?,?,?)
            ON CONFLICT(owner,item) DO UPDATE SET revision=excluded.revision,seq=excluded.seq,
            request=excluded.request,body=excluded.body`, owner, r.ID, r.Version, r.Seq, r.Request, data); err != nil {
			return nil, err
		}
		receipts = append(receipts, r)
	}
	if err = tx.Commit(); err != nil {
		return nil, err
	}
	return receipts, nil
}

// This is a coalesced feed. A later change to the same item moves its head
// forward, so pagination cannot lose it. Never advance past an unseen head.
func (s *Store) ExpenseChanges(owner string, after int64) (ExpensePage, error) {
	out := ExpensePage{Changes: []ExpenseChange{}, Cursor: after}
	if after < 0 {
		return out, ErrExpenseInvalid
	}
	tx, err := s.DB.Begin()
	if err != nil {
		return out, err
	}
	defer tx.Rollback()
	var latest int64
	if err = tx.QueryRow("SELECT coalesce(max(seq),0) FROM expense_operations WHERE owner=?", owner).Scan(&latest); err != nil {
		return out, err
	}
	if after > latest {
		return out, ErrExpenseConflict
	}
	rows, err := tx.Query("SELECT item,revision,seq,request,body FROM expense_heads WHERE owner=? AND seq>? ORDER BY seq LIMIT 101", owner, after)
	if err != nil {
		return out, err
	}
	defer rows.Close()
	for rows.Next() {
		if len(out.Changes) == 100 {
			out.More = true
			break
		}
		var c ExpenseChange
		var data []byte
		if err = rows.Scan(&c.ID, &c.Version, &c.Seq, &c.Request, &data); err != nil {
			return out, err
		}
		c.Deleted = data == nil
		if !c.Deleted {
			c.Entry = &ExpenseBody{}
			if err = json.Unmarshal(data, c.Entry); err != nil {
				return out, err
			}
		}
		out.Changes = append(out.Changes, c)
		out.Cursor = c.Seq
	}
	return out, rows.Err()
}
