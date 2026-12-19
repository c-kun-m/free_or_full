//go:build evalsemantic

package memory

import (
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
	defer rows.Close()
	var results []string
	for rows.Next() {
		var s string
		if err = rows.Scan(&s); err != nil {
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
