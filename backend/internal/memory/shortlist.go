package memory

import (
	"context"
	"database/sql"
)

// Mixed queries can contain both a nearly universal word and a rare word.
// Inspect up to 513 postings per term and take up to three complete short
// lists. A row outside their union can score at most the number of remaining
// terms. If it ties a hit in the priority/recency prefix, it must sort after
// that hit: the prefix uses the exact same device, order and rowid tie break.
// Use the complete ranking for every other tie or an incomplete top four.
func uncommonMatches(ctx context.Context, db *sql.DB, owner, keys string, local bool) ([]string, error) {
	rows, err := db.QueryContext(ctx, `WITH words AS MATERIALIZED(
        SELECT word.value AS term,(SELECT count(*) FROM (
            SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=word.value LIMIT 513
        )) AS n FROM json_each(?2) word
    ), short AS MATERIALIZED(
        SELECT term FROM words WHERE n BETWEEN 1 AND 512 AND EXISTS(SELECT 1 FROM words WHERE n=513)
        ORDER BY n,term LIMIT 3
    ), recent AS MATERIALIZED(
        SELECT id FROM memories WHERE owner=?1 AND state='confirmed' AND archived=0
        ORDER BY priority DESC,updated DESC,rowid DESC
        -- Stop before opening the chronology scan when there is no
        -- long posting. A false WHERE condition here can visit every
        -- confirmed note in the device before finding zero matches.
        LIMIT CASE WHEN EXISTS(SELECT 1 FROM short) THEN 12 ELSE 0 END
    ), shortlist AS MATERIALIZED(
        SELECT t.id FROM short q CROSS JOIN memory_terms t
        WHERE t.owner=?1 AND t.term=q.term
        UNION SELECT id FROM recent
    ), ranked AS MATERIALIZED(
        SELECT item.id,(SELECT count(*) FROM words w WHERE w.n>0 AND EXISTS(
            SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=w.term AND t.id=item.id
        )) AS score FROM shortlist item
    )
    SELECT m.body,h.score,(SELECT count(*) FROM words WHERE n>0)-(SELECT count(*) FROM short),
        h.id IN (SELECT id FROM recent)
    FROM ranked h CROSS JOIN memories m ON m.id=h.id
    WHERE h.score>0 AND m.owner=?1 AND `+eligibleSQL+`
    ORDER BY h.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 4`, owner, keys, local)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []string{}
	for rows.Next() {
		var body string
		var score, bound int
		var inPrefix bool
		if err = rows.Scan(&body, &score, &bound, &inPrefix); err != nil {
			return nil, err
		}
		if score < bound || (score == bound && !inPrefix) {
			return nil, nil
		}
		out = append(out, body)
	}
	return out, rows.Err()
}
