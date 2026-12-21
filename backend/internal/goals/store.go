package goals

import (
	"crypto/sha256"
	"database/sql"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"phoneassistant/internal/storage"
)

type Store struct {
	db      *sql.DB
	results resultWatchers
}

func Open(db *sql.DB) (*Store, error) {
	_, err := db.Exec(`CREATE TABLE IF NOT EXISTS goals(
        id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES devices(id),
        request TEXT NOT NULL,digest BLOB NOT NULL,topic TEXT NOT NULL,
        source TEXT REFERENCES dream_sources(id) ON DELETE CASCADE,
        state TEXT NOT NULL, automatic INTEGER NOT NULL,version INTEGER NOT NULL,priority INTEGER NOT NULL,
        updated INTEGER NOT NULL,expires INTEGER NOT NULL,window TEXT NOT NULL,body TEXT NOT NULL,
        UNIQUE(owner,request));
        CREATE INDEX IF NOT EXISTS goal_list ON goals(owner,updated DESC);
        CREATE INDEX IF NOT EXISTS goal_ready ON goals(automatic,state,owner,priority DESC,updated);
        CREATE INDEX IF NOT EXISTS goal_topic ON goals(owner,topic,state);
        CREATE INDEX IF NOT EXISTS goal_source ON goals(source);
        CREATE TABLE IF NOT EXISTS goal_tombstones(
            owner TEXT NOT NULL REFERENCES devices(id),request TEXT NOT NULL,PRIMARY KEY(owner,request));
        CREATE TRIGGER IF NOT EXISTS disarm_on_policy_change AFTER UPDATE OF body ON policies BEGIN
          UPDATE goals SET automatic=0,version=version+1,
            body=json_set(body,'$.version',version+1,'$.automatic',json('false'),'$.model','','$.policy_version',0,
                          '$.reason','policy_changed')
            WHERE owner=NEW.owner AND automatic=1;
        END;
        -- A process may have stopped just after dispatch. Never replay that step on startup.
        UPDATE goals SET state='held',automatic=0,version=version+1,
           body=json_set(body,'$.version',version+1,'$.state','held','$.reason','interrupted',
                         '$.automatic',json('false'),'$.model','','$.policy_version',0,
                         '$.steps['||json_extract(body,'$.completed')||'].state','held')
        WHERE state='running';`)
	if err != nil {
		return nil, err
	}
	return &Store{db: db}, nil
}

type row interface{ Scan(...any) error }

func scan(r row) (Goal, error) {
	var g Goal
	var b []byte
	if err := r.Scan(&b); err != nil {
		return g, err
	}
	if err := json.Unmarshal(b, &g); err != nil {
		return g, err
	}
	if g.Completed < 0 || g.Completed > len(g.Steps) || len(g.Steps) == 0 ||
		g.Completed == len(g.Steps) && g.State != "done" {
		return Goal{}, Invalid
	}
	return g, nil
}
func (s *Store) Get(owner, id string) (Goal, error) {
	return scan(s.db.QueryRow("SELECT body FROM goals WHERE owner=? AND id=?", owner, id))
}

func (s *Store) List(owner string) ([]Goal, error) {
	rows, err := s.db.Query(`SELECT body FROM goals WHERE owner=?
      ORDER BY state IN ('done','cancelled') ASC,priority DESC,updated DESC,rowid DESC LIMIT 100`, owner)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Goal{}
	for rows.Next() {
		g, err := scan(rows)
		if err != nil {
			return nil, err
		}
		for i := range g.Steps {
			g.Steps[i].Result = ""
			g.Steps[i].Sources = nil
		}
		out = append(out, g)
	}
	return out, rows.Err()
}

func (s *Store) Create(owner string, in Input, at time.Time) (Goal, error) {
	if !requestID.MatchString(in.Request) || strings.HasPrefix(in.Request, "suggest-") {
		return Goal{}, Invalid
	}
	tx, err := s.db.Begin()
	if err != nil {
		return Goal{}, err
	}
	defer tx.Rollback()
	g, err := insert(tx, owner, in, "", at)
	if err != nil {
		return Goal{}, err
	}
	return g, tx.Commit()
}

// Propose never grants permission. Source deletion cascades through a
// suggestion even after acceptance and the scheduler checks its version.
func Propose(tx *sql.Tx, owner, source, title string, at time.Time) error {
	in := Input{Request: "suggest-" + source, Title: title, Method: Outline, Priority: 1, Days: 30}
	_, err := insert(tx, owner, in, source, at)
	if errors.Is(err, Duplicate) || errors.Is(err, Invalid) || errors.Is(err, Conflict) {
		return nil
	}
	return err
}

func insert(tx *sql.Tx, owner string, in Input, source string, at time.Time) (Goal, error) {
	g, err := Build(in, at)
	if err != nil {
		return Goal{}, err
	}
	raw, err := json.Marshal(in)
	if err != nil {
		return Goal{}, err
	}
	digest := sha256.Sum256(raw)
	var id string
	var matches bool
	err = tx.QueryRow("SELECT id,digest=? FROM goals WHERE owner=? AND request=?", digest[:], owner, in.Request).Scan(&id, &matches)
	if err == nil {
		if !matches {
			return Goal{}, Conflict
		}
		return scan(tx.QueryRow("SELECT body FROM goals WHERE owner=? AND id=?", owner, id))
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return Goal{}, err
	}
	var blocked bool
	if err = tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM goal_tombstones WHERE owner=? AND request=?)`, owner, in.Request).Scan(&blocked); err != nil {
		return Goal{}, err
	}
	if blocked {
		return Goal{}, Conflict
	}
	if err = available(tx, owner, g, at); err != nil {
		return Goal{}, err
	}
	if source != "" {
		var ok bool
		if err = tx.QueryRow("SELECT EXISTS(SELECT 1 FROM dream_sources WHERE id=? AND owner=?)", source, owner).Scan(&ok); err != nil {
			return Goal{}, err
		}
		if !ok {
			return Goal{}, Invalid
		}
		g.Origin = source
		g.State = "proposed"
	}
	body, err := json.Marshal(g)
	if err != nil {
		return Goal{}, err
	}
	_, err = tx.Exec(`INSERT INTO goals(id,owner,request,digest,topic,source,state,automatic,version,priority,updated,expires,window,body)
        VALUES(?,?,?,?,?,NULLIF(?,''),?,0,1,?,?,?,'',?)`,
		g.ID, owner, in.Request, digest[:], strings.ToLower(g.Title), source, g.State, g.Priority, g.Updated, g.Expires, string(body))
	return g, err
}

func available(tx *sql.Tx, owner string, g Goal, at time.Time) error {
	var taken bool
	err := tx.QueryRow(`SELECT EXISTS(SELECT 1 FROM goals WHERE owner=? AND topic=? AND id!=? AND expires>? AND state NOT IN ('cancelled','done'))`,
		owner, strings.ToLower(g.Title), g.ID, at.UnixMilli()).Scan(&taken)
	if err != nil {
		return err
	}
	if taken {
		return Duplicate
	}
	return nil
}

// Mutate serializes an owner action or a worker checkpoint with its version
// check. No transaction remains open during provider I/O.
func (s *Store) Mutate(owner, id string, at time.Time, change func(*Goal) error) (Goal, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return Goal{}, err
	}
	defer tx.Rollback()
	g, err := scan(tx.QueryRow("SELECT body FROM goals WHERE owner=? AND id=?", owner, id))
	if err != nil {
		return Goal{}, err
	}
	title, expires, previous := g.Title, g.Expires, g.State
	if err = change(&g); err != nil {
		return Goal{}, err
	}
	if g.Title != title || g.Expires != expires {
		if err = available(tx, owner, g, at); err != nil {
			return Goal{}, err
		}
	}
	old := g.Version
	g.Version++
	g.Updated = at.UnixMilli()
	b, err := json.Marshal(g)
	if err != nil {
		return Goal{}, err
	}
	result, err := tx.Exec(`UPDATE goals SET topic=?,state=?,automatic=?,version=?,priority=?,updated=?,expires=?,window=?,body=?
       WHERE owner=? AND id=? AND version=?`, strings.ToLower(g.Title), g.State, g.Automatic, g.Version, g.Priority, g.Updated, g.Expires, g.Window, string(b), owner, id, old)
	if err != nil {
		return Goal{}, err
	}
	if n, err := result.RowsAffected(); err != nil || n != 1 {
		return Goal{}, Conflict
	}
	if err = tx.Commit(); err != nil {
		return Goal{}, err
	}
	if previous != "done" && completedResearch(g, at.UnixMilli()) {
		s.results.signal(owner)
	}
	return g, nil
}

func (s *Store) Delete(owner, id string, version int) error {
	tx, err := s.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	r, err := tx.Exec(`INSERT INTO goal_tombstones SELECT owner,request FROM goals WHERE owner=? AND id=? AND version=?`, owner, id, version)
	if err != nil {
		return err
	}
	if n, err := r.RowsAffected(); err != nil || n != 1 {
		return Conflict
	}
	if _, err = tx.Exec("DELETE FROM goals WHERE owner=? AND id=?", owner, id); err != nil {
		return err
	}
	return tx.Commit()
}

func (s *Store) Owners(at time.Time) ([]string, error) {
	rows, err := s.db.Query(`SELECT DISTINCT g.owner FROM goals g JOIN devices d ON d.id=g.owner
        WHERE g.automatic=1 AND g.state='ready' AND g.expires>? AND d.revoked=0`, at.UnixMilli())
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []string
	for rows.Next() {
		var owner string
		if err = rows.Scan(&owner); err != nil {
			return nil, err
		}
		out = append(out, owner)
	}
	return out, rows.Err()
}

func (s *Store) Due(owner, window string, at time.Time) (Goal, error) {
	return scan(s.db.QueryRow(`SELECT body FROM goals WHERE owner=? AND automatic=1 AND state='ready' AND expires>? AND window<?
        AND EXISTS (SELECT 1 FROM devices WHERE id=goals.owner AND revoked=0)
        ORDER BY priority DESC,updated ASC,rowid ASC LIMIT 1`, owner, at.UnixMilli(), window))
}

// Generate a fresh run ID only on a successful transition out of ready.
func (s *Store) Claim(owner string, g Goal, window, model string, policy int, at time.Time) (Goal, error) {
	run := storage.ID()
	return s.Mutate(owner, g.ID, at, func(current *Goal) error {
		return current.Begin(run, window, model, g.Version, policy, at)
	})
}
