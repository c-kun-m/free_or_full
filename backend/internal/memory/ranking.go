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

// Complete rare lists give a lower-cost, provable prefix when a common
// term would overflow the ordinary pool. Count at most 513 entries per
// word, collect no more than 512 postings across *whole* lists, and probe
// membership of the remaining words for those candidate IDs. An ID outside
// this union could at best match every remaining word. A tie with that
// upper bound is unsafe regardless of priority or recency, so never send it.
const prefixRankingSQL = `WITH counts AS MATERIALIZED (
    SELECT w.value AS term,(SELECT count(*) FROM (
        SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=w.value LIMIT 513
    )) AS n FROM json_each(?2) w
), budget AS MATERIALIZED (
    SELECT term,sum(n) OVER (ORDER BY n,term) AS cumulative FROM counts WHERE n>0
), pool AS MATERIALIZED (
    SELECT t.id,count(*) AS hits FROM budget b CROSS JOIN memory_terms t
    WHERE b.cumulative<=512 AND t.owner=?1 AND t.term=b.term GROUP BY t.id
), rest AS MATERIALIZED (
    SELECT term FROM budget WHERE cumulative>512
), ranked AS MATERIALIZED (
    SELECT p.id,p.hits+(SELECT count(*) FROM rest r WHERE EXISTS(
        SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=r.term AND t.id=p.id
    )) AS score FROM pool p
)
SELECT m.id,m.version,m.priority,m.body FROM ranked s CROSS JOIN memories m ON m.id=s.id
WHERE s.score>(SELECT count(*) FROM rest) AND m.owner=?1 AND ` + eligibleSQL + `
ORDER BY s.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 16`

// Never rank a partial posting list. Require the stricter external eligibility
// filter even though the reranker is local. A private, local-only or actively
// disputed note may not be disclosed to an additional model.
func rankingPool(ctx context.Context, db *sql.DB, owner, query string, fullText bool) ([]RankNote, error) {
	return eligibleRankingPool(ctx, db, owner, query, fullText, false)
}

// Use the same bounded posting lists for local, in-process evidence selection.
// An embedding model must continue to go through rankingPool above.
func eligibleRankingPool(ctx context.Context, db *sql.DB, owner, query string, fullText, local bool) ([]RankNote, error) {
	tokens := terms(strings.TrimSpace(query), 64)
	if len(tokens) == 0 {
		return nil, nil
	}
	keys, err := json.Marshal(tokens)
	if err != nil {
		return nil, err
	}
	const directRankingSQL = `WITH hits AS MATERIALIZED (
        SELECT t.id FROM json_each(?2) words CROSS JOIN memory_terms t
        WHERE t.owner=?1 AND t.term=words.value LIMIT 513
    ), shortlist AS (
        SELECT id,count(*) AS score FROM hits WHERE (SELECT count(*) FROM hits)<=512 GROUP BY id
    )
    SELECT m.id, m.version, m.priority, m.body FROM shortlist s CROSS JOIN memories m ON m.id=s.id
    WHERE m.owner=?1 AND ` + eligibleSQL + `
    ORDER BY s.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 16`
	load := func(querySQL string) ([]RankNote, error) {
		rows, err := db.QueryContext(ctx, querySQL, owner, string(keys), local)
		if err != nil {
			return nil, err
		}
		return scanRankingPool(rows, strings.TrimSpace(query), tokens, fullText)
	}
	notes, err := load(directRankingSQL)
	// Keep the frozen full-text evaluation arm on its original rule.
	if err != nil || fullText || len(notes) > 0 || len(tokens) < 2 {
		return notes, err
	}
	return load(prefixRankingSQL)
}

func scanRankingPool(rows *sql.Rows, query string, tokens []string, fullText bool) ([]RankNote, error) {
	defer rows.Close()
	var out []RankNote
	for rows.Next() {
		var item RankNote
		if err := rows.Scan(&item.ID, &item.Version, &item.Priority, &item.Text); err != nil {
			return nil, err
		}
		if !fullText {
			item.Text = excerpt(item.Text, query, tokens)
		}
		out = append(out, item)
	}
	return out, rows.Err()
}

func RankingPool(ctx context.Context, db *sql.DB, owner, query string) ([]RankNote, error) {
	return rankingPool(ctx, db, owner, query, false)
}

// FocusedCandidates widens a full four-slot window inside the process only.
// No partial posting list is ranked. Sparse and single-character queries
// retain ordinary recall semantics. The caller must narrow to four or fewer
// excerpts before constructing any prompt and recheck at dispatch.
func FocusedCandidates(ctx context.Context, db *sql.DB, owner, query string, local bool) ([]string, error) {
	top, err := recall(ctx, db, owner, query, local)
	if err != nil || len(top) < 4 {
		return top, err
	}
	pool, err := eligibleRankingPool(ctx, db, owner, query, false, local)
	if err != nil {
		return nil, err
	}
	if len(pool) <= len(top) {
		return top, nil
	}
	out := make([]string, len(pool))
	for i, note := range pool {
		out[i] = note.Text
	}
	return out, nil
}
