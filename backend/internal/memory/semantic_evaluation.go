//go:build evalsemantic

package memory

import (
	"database/sql"
	"encoding/json"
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
	tokens := terms(strings.TrimSpace(query), 64)
	if len(tokens) == 0 {
		return nil, nil
	}
	keys, err := json.Marshal(tokens)
	if err != nil {
		return nil, err
	}
	rows, err := db.Query(`WITH hits AS MATERIALIZED (
        SELECT t.id FROM json_each(?2) words CROSS JOIN memory_terms t
        WHERE t.owner=?1 AND t.term=words.value LIMIT 513
    ), shortlist AS (
        SELECT id,count(*) AS score FROM hits WHERE (SELECT count(*) FROM hits)<=512 GROUP BY id
    )
    SELECT m.body FROM shortlist s CROSS JOIN memories m ON m.id=s.id
    WHERE m.owner=?1 AND `+eligibleSQL+`
    ORDER BY s.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 16`, owner, string(keys), false)
	if err != nil {
		return nil, err
	}
	return evaluationBodies(rows)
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
