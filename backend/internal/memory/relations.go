package memory

import (
	"context"
	"database/sql"
	"strings"
)

type Relation struct {
	Entry  Entry  `json:"entry"`
	Reason string `json:"reason"`
	Linked bool   `json:"linked"`
}

// Relations use indexed claims, shared labels, normalized text signatures and
// explicit symmetric links. They are for user review, never extra chat context.
func (s *Store) Related(owner, id string) ([]Relation, error) {
	tx, err := s.DB.Begin()
	if err != nil {
		return nil, err
	}
	defer tx.Rollback()
	home, err := get(tx, owner, id)
	if err != nil {
		return nil, err
	}
	rows, err := tx.Query(`WITH candidates(id,rank) AS(
        SELECT b,3 FROM memory_links WHERE owner=?1 AND a=?2 UNION ALL
        SELECT a,3 FROM memory_links WHERE owner=?1 AND b=?2 UNION ALL
        SELECT t.id,1 FROM memory_tags me JOIN memory_tags t ON t.owner=me.owner AND t.tag=me.tag
        WHERE me.owner=?1 AND me.id=?2 AND t.id!=?2 UNION ALL
        SELECT m.id,CASE WHEN m.stance!=?4 THEN 5 ELSE 2 END FROM memories m
        WHERE m.owner=?1 AND m.topic!='' AND m.topic=?3 AND m.id!=?2 AND m.state='confirmed' UNION ALL
        SELECT m.id,4 FROM memories m WHERE m.owner=?1 AND m.id!=?2 AND m.signature IS NOT NULL
        AND m.signature=(SELECT signature FROM memories WHERE owner=?1 AND id=?2)
    )
    SELECT c.id,max(c.rank),max(c.rank=3) FROM candidates c JOIN memories m ON m.owner=?1 AND m.id=c.id
    WHERE m.state='confirmed' GROUP BY c.id ORDER BY max(c.rank) DESC,m.archived,m.updated DESC,m.rowid DESC LIMIT 24`,
		owner, id, home.ClaimKey, home.ClaimValue)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Relation{}
	reasons := [...]string{"", "tag", "topic", "manual", "duplicate", "conflict"}
	for rows.Next() {
		var r Relation
		var rank int
		if err = rows.Scan(&r.Entry.ID, &rank, &r.Linked); err != nil {
			return nil, err
		}
		r.Reason = reasons[rank]
		out = append(out, r)
	}
	if err = rows.Err(); err != nil {
		return nil, err
	}
	rows.Close()
	for i := range out {
		out[i].Entry, err = get(tx, owner, out[i].Entry.ID)
		if err != nil {
			return nil, err
		}
	}
	return out, nil
}

// Browse returns the selected review queue on the computer, even when the
// desired entry falls outside the client's small offline snapshot.
func (s *Store) Browse(owner, q, filter string, offset int) ([]Entry, error) {
	if len(q) > 512 || offset < 0 || offset > 1_000_000 {
		return nil, Invalid
	}
	q = strings.TrimSpace(q)
	order := " ORDER BY m.updated DESC,m.rowid DESC"
	query := selectEntry + " WHERE m.owner=?"
	limit := 100
	switch filter {
	case "", "all":
	case "offline":
		// Prioritize pinned, confirmed facts even if they predate the latest
		// hundred rows. Explicitly private material stays on the computer.
		if offset != 0 || q != "" {
			return nil, Invalid
		}
		query += " AND m.state='confirmed' AND m.archived=0 AND m.tentative=0 AND m.private=0 AND (m.expires=0 OR m.expires>unixepoch('subsec')*1000) AND NOT (" + activeClaim + ")"
		order = " ORDER BY m.priority DESC,m.updated DESC,m.rowid DESC"
		limit = 50
	case "active":
		query += " AND m.state='confirmed' AND m.archived=0 AND (m.expires=0 OR m.expires>unixepoch('subsec')*1000)"
		order = " ORDER BY m.priority DESC,m.updated DESC,m.rowid DESC"
	case "pending":
		query += " AND m.state='pending'"
	case "archive":
		query += " AND (m.archived=1 OR (m.expires>0 AND m.expires<=unixepoch('subsec')*1000))"
	case "review":
		query += " AND m.archived=0 AND ((" + activeClaim + ") OR (" + duplicateClaim + ") OR m.tentative=1 OR (m.expires>0 AND m.expires<(unixepoch('subsec')+604800)*1000))"
	case "pinned":
		query += " AND m.priority>=4 AND m.archived=0"
	default:
		return nil, Invalid
	}
	args := []any{owner}
	if q != "" {
		if strings.ToLower(q) == strings.ToUpper(q) {
			query += " AND (instr(m.body,?)>0"
		} else {
			query += " AND (instr(lower(m.body),lower(?))>0"
		}
		query += " OR m.id IN(SELECT id FROM memory_tags WHERE owner=? AND tag=?))"
		args = append(args, q, owner, normalized(q))
	}
	rows, err := s.DB.Query(query+order+" LIMIT ? OFFSET ?", append(args, limit, offset)...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]Entry, 0, 100)
	for rows.Next() {
		e, err := entryFrom(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

// Terms with no postings for this owner cannot affect any score. This
// includes many prefixes and question particles in natural-language queries.
// A hit covering every remaining term already has the maximum score.
// If four of the top ranked eligible rows do, nothing outside this prefix
// can outrank them. A NULL sentinel (bodies are NOT NULL) certifies that
// there is no posting for this owner, so no second or third query is needed.
func fullMatches(ctx context.Context, db *sql.DB, owner, keys string, local bool) ([]string, bool, error) {
	rows, err := db.QueryContext(ctx, `WITH words AS MATERIALIZED(
        SELECT value FROM json_each(?2) w WHERE EXISTS(
            SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=w.value
        )
    ), recent AS MATERIALIZED(
        SELECT id FROM memories WHERE owner=?1 AND state='confirmed' AND archived=0
        ORDER BY priority DESC,updated DESC,rowid DESC LIMIT 12
    )
    SELECT body FROM (
    SELECT m.body,m.priority,m.updated,m.rowid AS tie FROM recent r CROSS JOIN memories m ON m.id=r.id
    WHERE EXISTS(SELECT 1 FROM words) AND m.owner=?1 AND `+eligibleSQL+` AND NOT EXISTS(
        SELECT 1 FROM words word WHERE NOT EXISTS(
            SELECT 1 FROM memory_terms t WHERE t.owner=?1 AND t.term=word.value AND t.id=m.id
        )
    )
    UNION ALL SELECT NULL,NULL,NULL,NULL WHERE NOT EXISTS(SELECT 1 FROM words)
    ) ORDER BY priority DESC,updated DESC,tie DESC LIMIT 4`, owner, keys, local)
	if err != nil {
		return nil, false, err
	}
	defer rows.Close()
	facts := []string{}
	for rows.Next() {
		var body sql.NullString
		if err = rows.Scan(&body); err != nil {
			return nil, false, err
		}
		if !body.Valid {
			return nil, true, nil
		}
		facts = append(facts, body.String)
	}
	return facts, len(facts) == 4, rows.Err()
}
