//go:build evalmodel

package memory

import (
	"crypto/sha256"
	"database/sql"
	"fmt"
	"time"
)

// EvaluationArchiveText is also used to attribute distractors in capture
// tests. The grader can distinguish them without writing note bodies to logs.
func EvaluationArchiveText(index int) string {
	return fmt.Sprintf("日常记录：晚间散步第%d段。", index+1)
}

// SeedEvaluationArchive adds older, unrelated confirmed notes under the
// same paired device in a fresh synthetic trial. Use the real indexer but
// exclude the cost of 768 individual full commits from the chat latency.
func SeedEvaluationArchive(db *sql.DB, owner string) (int, error) {
	tx, err := db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	var count int
	if err := tx.QueryRow("SELECT count(*) FROM memories").Scan(&count); err != nil {
		return 0, err
	}
	if count != 0 {
		return 0, fmt.Errorf("archive trial requires an empty fixture")
	}
	const size = 768
	for i := range size {
		text := EvaluationArchiveText(i)
		sum := sha256.Sum256([]byte(text))
		entry := Entry{ID: fmt.Sprintf("%x", sum[:16]), Text: text}
		stamp := time.Unix(1704067200+int64(i), 0).UTC().Format(time.RFC3339)
		if _, err := tx.Exec(`INSERT INTO memories(id,owner,category,body,state,version,updated)
			VALUES(?,?,'memory',?,'confirmed',1,?)`, entry.ID, owner, text, stamp); err != nil {
			return 0, err
		}
		if err := index(tx, entry); err != nil {
			return 0, err
		}
	}
	return size, tx.Commit()
}
