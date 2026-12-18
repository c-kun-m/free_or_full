package memory

import "database/sql"

// Mixed queries can contain both a nearly universal word and a rare word.
// Inspect at most 513 index keys per term to pick up to three short posting
// lists. A row outside their union can score at most the number of remaining
// terms. Accept this result only if fourth place strictly exceeds that bound.
// In particular a tie always goes through the complete ranking.
func uncommonMatches(db *sql.DB, owner, keys string, local bool) ([]string, error) {
	rows, err := db.Query(`WITH words AS MATERIALIZED(
        SELECT word.value AS term,(SELECT count(*) FROM (
            SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=word.value LIMIT 513
        )) AS n FROM json_each(?2) word
    ), short AS MATERIALIZED(
        SELECT term FROM words WHERE n BETWEEN 1 AND 512 ORDER BY n LIMIT 3
    ), shortlist AS MATERIALIZED(
        SELECT DISTINCT t.id FROM short q CROSS JOIN memory_terms t
        WHERE t.owner=?1 AND t.term=q.term AND EXISTS(SELECT 1 FROM words WHERE n=513)
    ), ranked AS MATERIALIZED(
        SELECT item.id,(SELECT count(*) FROM words w WHERE w.n>0 AND EXISTS(
            SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=w.term AND t.id=item.id
        )) AS score FROM shortlist item
    )
    SELECT m.body,h.score,(SELECT count(*) FROM words WHERE n>0)-(SELECT count(*) FROM short)
    FROM ranked h CROSS JOIN memories m ON m.id=h.id
    WHERE m.owner=?1 AND `+eligibleSQL+`
    ORDER BY h.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 4`, owner, keys, local)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []string{}
	for rows.Next() {
		var body string
		var score, bound int
		if err = rows.Scan(&body, &score, &bound); err != nil {
			return nil, err
		}
		if score <= bound {
			return nil, nil
		}
		out = append(out, body)
	}
	return out, rows.Err()
}
