package memory

import (
	"database/sql"
	"errors"
	"regexp"

	"phoneassistant/internal/storage"
)

var requestID = regexp.MustCompile("^[A-Za-z0-9_-]{1,100}$")

func Sensitive(text string) bool { return credential.MatchString(text) }

const selectSource = `SELECT s.id,s.category,CASE WHEN s.chat IS NULL THEN s.body ELSE
 json_extract(CAST(r.body AS TEXT),'$.prompt') END,COALESCE(s.chat,''),s.state,COALESCE(s.run,''),s.created
 FROM dream_sources s LEFT JOIN records r ON r.id=s.chat AND r.owner=s.owner WHERE s.owner=? `

type scanner interface{ Scan(...any) error }

func readSource(row scanner) (Source, error) {
	var s Source
	err := row.Scan(&s.ID, &s.Category, &s.Text, &s.Chat, &s.State, &s.Run, &s.Created)
	return s, err
}

func (s *Store) Enqueue(owner string, n Note) (Source, error) {
	var zero Source
	text, err := clean(n.Text, 8000)
	if err != nil || !requestID.MatchString(n.Request) || (n.Category != "memory" && n.Category != "reflection" && n.Category != "research") {
		return zero, Invalid
	}
	_, err = s.DB.Exec(`INSERT INTO dream_sources(id,owner,category,body,state,created,request)
      VALUES(?,?,?,?,'queued',?,?) ON CONFLICT(owner,request) DO NOTHING`, storage.ID(), owner, n.Category, text, storage.Now(), n.Request)
	if err != nil {
		return zero, err
	}
	result, err := readSource(s.DB.QueryRow(selectSource+" AND s.request=?", owner, n.Request))
	if err == nil && (result.Category != n.Category || result.Text != text) {
		return zero, Conflict
	}
	return result, err
}

func (s *Store) Sources(owner, run string) ([]Source, error) {
	suffix := "AND s.state IN ('queued','running','held') ORDER BY s.rowid LIMIT 100"
	args := []any{owner}
	if run != "" {
		suffix = "AND s.run=? ORDER BY s.rowid"
		args = append(args, run)
	}
	return s.sources(suffix, args...)
}

func (s *Store) sources(suffix string, args ...any) ([]Source, error) {
	rows, err := s.DB.Query(selectSource+suffix, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	items := []Source{}
	for rows.Next() {
		src, err := readSource(rows)
		if err != nil {
			return nil, err
		}
		items = append(items, src)
	}
	return items, rows.Err()
}

// A small oldest-first batch is selected without copying the prompt into a job.
func (s *Store) Batch(owner, category string, collect bool) ([]Source, error) {
	items, err := s.sources("AND s.category=? AND s.state='queued' AND (s.chat IS NULL OR ?) ORDER BY s.rowid LIMIT 12", owner, category, collect)
	if err != nil {
		return nil, err
	}
	total := 0
	for i, item := range items {
		total += len(item.Text)
		if total > 12000 {
			return items[:i], nil
		}
	}
	return items, nil
}

func Claim(tx *sql.Tx, owner, run string, sources []Source) error {
	for _, src := range sources {
		result, err := tx.Exec("UPDATE dream_sources SET state='running',run=? WHERE id=? AND owner=? AND state='queued'", run, src.ID, owner)
		if err != nil {
			return err
		}
		if n, e := result.RowsAffected(); e != nil || n != 1 {
			return Conflict
		}
	}
	return nil
}

func Finish(tx *sql.Tx, owner, run, state string) error {
	result, err := tx.Exec("UPDATE dream_sources SET state=?,run=CASE WHEN ?='queued' THEN NULL ELSE run END WHERE owner=? AND run=? AND state='running'", state, state, owner, run)
	if err != nil {
		return err
	}
	n, err := result.RowsAffected()
	if err != nil {
		return err
	}
	if n == 0 && state == "processed" {
		return Conflict
	}
	return nil
}

// Forgetting a source invalidates the complete derived batch, including the
// term postings of a confirmed candidate. Original chat history is separate.
func (s *Store) Remove(owner, id string, source bool) (string, error) {
	tx, err := s.DB.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	table := "memories"
	if !source {
		var locked bool
		if err = tx.QueryRow("SELECT locked FROM memories WHERE owner=? AND id=?", owner, id).Scan(&locked); err != nil {
			return "", err
		}
		if locked {
			return "", Locked
		}
	}
	if source {
		table = "dream_sources"
	}
	var run string
	err = tx.QueryRow("SELECT COALESCE(run,'') FROM "+table+" WHERE owner=? AND id=?", owner, id).Scan(&run)
	if err != nil {
		return "", err
	}
	if _, err = tx.Exec("DELETE FROM "+table+" WHERE owner=? AND id=?", owner, id); err != nil {
		return "", err
	}
	if run != "" {
		if _, err = tx.Exec("DELETE FROM memories WHERE owner=? AND run=?", owner, run); err != nil {
			return "", err
		}
		if source {
			_, err = tx.Exec("UPDATE dream_sources SET state='held',run=NULL WHERE owner=? AND run=?", owner, run)
		} else {
			_, err = tx.Exec("DELETE FROM dream_sources WHERE owner=? AND run=?", owner, run)
		}
		if err != nil {
			return "", err
		}
	}
	return run, tx.Commit()
}

func (s *Store) Retry(owner, id string) error {
	res, err := s.DB.Exec("UPDATE dream_sources SET state='queued',run=NULL WHERE owner=? AND id=? AND state='held'", owner, id)
	if err != nil {
		return err
	}
	n, err := res.RowsAffected()
	if err != nil {
		return err
	}
	if n != 1 {
		return sql.ErrNoRows
	}
	return nil
}

func (s *Store) Owners() ([]string, error) {
	rows, err := s.DB.Query(`SELECT DISTINCT s.owner FROM dream_sources s JOIN devices d ON d.id=s.owner
       JOIN policies p ON p.owner=s.owner WHERE d.revoked=0 AND s.state='queued'
       AND json_extract(p.body,'$.dream_enabled') AND json_extract(p.body,'$.enabled')
       AND NOT json_extract(p.body,'$.paused') ORDER BY s.owner`)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var owners []string
	for rows.Next() {
		var owner string
		if err := rows.Scan(&owner); err != nil {
			return nil, err
		}
		owners = append(owners, owner)
	}
	return owners, rows.Err()
}

func (s *Store) Eligible(owner string) (bool, error) {
	var ok bool
	err := s.DB.QueryRow("SELECT revoked=0 FROM devices WHERE id=?", owner).Scan(&ok)
	if errors.Is(err, sql.ErrNoRows) {
		return false, nil
	}
	return ok, err
}
