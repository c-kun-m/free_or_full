//go:build evalsemantic

package memory

import (
	"context"
	"database/sql"
	"strings"
)

// This accessor is compiled solely for the local synthetic semantic benchmark.
// Apply the normal owner and external-model eligibility rules before ranking.
// With no approved material return no rows; never substitute all devices.
func EvaluationRecent(db *sql.DB, owner string) ([]string, error) {
	rows, err := db.Query("SELECT m.body FROM memories m WHERE m.owner=?1 AND "+eligibleSQL+
		" ORDER BY m.priority DESC,m.updated DESC,m.rowid DESC LIMIT ?2", owner, 16, false)
	if err != nil {
		return nil, err
	}
	return evaluationBodies(rows)
}

// EvaluationMatching tests a bounded expansion of lexical candidates. Do not
// rank a partial posting list: if 512 postings are insufficient, keep B3.
// Count only IDs here. No body crosses the normal eligibility boundary.
func EvaluationMatching(db *sql.DB, owner, query string) ([]string, error) {
	pool, err := rankingPool(context.Background(), db, owner, query, true)
	if err != nil {
		return nil, err
	}
	var results []string
	for _, item := range pool {
		results = append(results, item.Text)
	}
	return results, nil
}

func evaluationBodies(rows *sql.Rows) ([]string, error) {
	defer rows.Close()
	var results []string
	for rows.Next() {
		var s string
		if err := rows.Scan(&s); err != nil {
			return nil, err
		}
		results = append(results, s)
	}
	return results, rows.Err()
}

func EvaluationExcerpt(body, query string) string {
	query = strings.TrimSpace(query)
	return excerpt(body, query, terms(query, 64))
}
