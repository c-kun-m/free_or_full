package memory

import (
	"path/filepath"
	"strings"
	"testing"

	"phoneassistant/internal/storage"
)

func TestCredentialDetectionDistinguishesTaskNames(t *testing.T) {
	if Sensitive("task-budget-analysis") || !Sensitive("密钥sk-"+strings.Repeat("X", 32)) {
		t.Fatal("credential boundary mismatch")
	}
}

func TestIndexScopeBoundsAndCleanup(t *testing.T) {
	db, err := storage.Open(filepath.Join(t.TempDir(), "index.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	_, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('phone','phone',x'11'),('other','other',x'22')")
	if err != nil {
		t.Fatal(err)
	}
	m, err := Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	for range 5 {
		if _, err = m.Save("phone", "", Edit{Text: "Coffee " + strings.Repeat("燕麦", 200)}); err != nil {
			t.Fatal(err)
		}
	}
	best, err := m.Save("phone", "", Edit{Text: "Coffee 燕麦咖啡"})
	if err != nil {
		t.Fatal(err)
	}
	if _, err = m.Save("other", "", Edit{Text: "Coffee 燕麦咖啡 加糖"}); err != nil {
		t.Fatal(err)
	}
	results, err := Recall(db.DB, "phone", "COFFEE 燕麦咖啡 加糖")
	if err != nil || len(results) != 4 || results[0] != best.Text || len([]rune(results[1])) != 300 {
		t.Fatal("ranking or bounds", err)
	}
	if _, err = m.Remove("phone", best.ID, false); err != nil {
		t.Fatal(err)
	}
	var n int
	if err = db.DB.QueryRow("SELECT count(*) FROM memory_terms WHERE id=?", best.ID).Scan(&n); err != nil || n != 0 {
		t.Fatal("orphaned postings", err)
	}
}

func TestCrashHoldsOutstandingInputsUntilExplicitRetry(t *testing.T) {
	db, err := storage.Open(filepath.Join(t.TempDir(), "restart.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	_, err = db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'11')")
	if err != nil {
		t.Fatal(err)
	}
	m, err := Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	s, err := m.Enqueue("a", Note{Request: "one", Category: "reflection", Text: "稍后复盘"})
	if err != nil {
		t.Fatal(err)
	}
	tx, err := db.DB.Begin()
	if err != nil {
		t.Fatal(err)
	}
	if err = Claim(tx, "a", "interrupted", []Source{s}); err != nil {
		t.Fatal(err)
	}
	if err = tx.Commit(); err != nil {
		t.Fatal(err)
	}
	m, err = Open(db.DB)
	if err != nil {
		t.Fatal(err)
	}
	if batch, err := m.Batch("a", "reflection", true); err != nil || len(batch) != 0 {
		t.Fatal("replayed interrupted source")
	}
	if err = m.Retry("a", s.ID); err != nil {
		t.Fatal(err)
	}
	if batch, err := m.Batch("a", "reflection", true); err != nil || len(batch) != 1 || batch[0].Run != "" {
		t.Fatal("explicit retry failed")
	}
}
