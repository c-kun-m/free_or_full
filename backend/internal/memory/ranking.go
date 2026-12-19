package memory

import (
	"context"
	"database/sql"
	"encoding/json"
	"strings"
)

// RankNote includes the revision so an in-flight embedding cannot silently
// reuse an excerpt that has since been edited, expired, deleted or hidden.
type RankNote struct {
	ID, Text          string
	Version, Priority int
}

// Never rank a partial posting list. Require the stricter external eligibility
// filter even though the reranker is local. A private, local-only or actively
// disputed note may not be disclosed to an additional model.
func rankingPool(ctx context.Context, db *sql.DB, owner, query string, fullText bool) ([]RankNote, error) {
	tokens := terms(strings.TrimSpace(query), 64)
	if len(tokens) == 0 {
		return nil, nil
	}
	keys, err := json.Marshal(tokens)
	if err != nil {
		return nil, err
	}
	rows, err := db.QueryContext(ctx, `WITH hits AS MATERIALIZED (
        SELECT t.id FROM json_each(?2) words CROSS JOIN memory_terms t
        WHERE t.owner=?1 AND t.term=words.value LIMIT 513
    ), shortlist AS (
        SELECT id,count(*) AS score FROM hits WHERE (SELECT count(*) FROM hits)<=512 GROUP BY id
    )
    SELECT m.id, m.version, m.priority, m.body FROM shortlist s CROSS JOIN memories m ON m.id=s.id
    WHERE m.owner=?1 AND `+eligibleSQL+`
    ORDER BY s.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 16`, owner, string(keys), false)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []RankNote
	for rows.Next() {
		var item RankNote
		if err := rows.Scan(&item.ID, &item.Version, &item.Priority, &item.Text); err != nil {
			return nil, err
		}
		if !fullText {
			item.Text = excerpt(item.Text, strings.TrimSpace(query), tokens)
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

func RankingPool(ctx context.Context, db *sql.DB, owner, query string) ([]RankNote, error) {
	return rankingPool(ctx, db, owner, query, false)
}
