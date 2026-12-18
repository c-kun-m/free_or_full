// Package memory keeps confirmed facts separate from unreviewed model output.
// All retrieval is scoped to one paired device. No network is required.
package memory

import (
	"database/sql"
	"encoding/json"
	"errors"
	"regexp"
	"strings"
	"unicode"
	"unicode/utf8"

	"phoneassistant/internal/storage"
)

var Invalid = errors.New("invalid memory input")
var Conflict = errors.New("memory changed")
var credential = regexp.MustCompile(`(?i)(sk-[a-z0-9_-]{12,}|bearer\s+[a-z0-9._-]{10,}|-----BEGIN .{0,24}PRIVATE KEY-----)`)

type Store struct{ DB *sql.DB }
type Entry struct {
	ID       string `json:"id"`
	Category string `json:"category"`
	Text     string `json:"text"`
	State    string `json:"state"`
	Version  int    `json:"version"`
	Updated  string `json:"updated_at"`
	Run      string `json:"run_id,omitempty"`
}
type Edit struct {
	Text    string `json:"text"`
	Version int    `json:"version"`
}
type Source struct {
	ID       string `json:"id"`
	Category string `json:"category"`
	Text     string `json:"text"`
	Chat     string `json:"chat_id,omitempty"`
	State    string `json:"state"`
	Run      string `json:"run_id,omitempty"`
	Created  string `json:"created_at"`
}
type Note struct {
	Request  string `json:"request_id"`
	Category string `json:"category"`
	Text     string `json:"text"`
}

func Open(db *sql.DB) (*Store, error) {
	_, err := db.Exec(`
    CREATE TABLE IF NOT EXISTS memories(
        id TEXT PRIMARY KEY,owner TEXT NOT NULL REFERENCES devices(id), category TEXT NOT NULL,
        body TEXT NOT NULL,state TEXT NOT NULL,version INTEGER NOT NULL,updated TEXT NOT NULL,
        run TEXT UNIQUE);
    CREATE INDEX IF NOT EXISTS memory_recent ON memories(owner,updated DESC);
    CREATE TABLE IF NOT EXISTS memory_terms(
        term TEXT NOT NULL,id TEXT NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
        PRIMARY KEY(term,id));
    CREATE INDEX IF NOT EXISTS memory_postings ON memory_terms(id);
    CREATE TABLE IF NOT EXISTS dream_sources(
        id TEXT PRIMARY KEY,owner TEXT NOT NULL REFERENCES devices(id), category TEXT NOT NULL,
        body TEXT NOT NULL DEFAULT '', chat TEXT UNIQUE REFERENCES records(id) ON DELETE CASCADE,
        state TEXT NOT NULL,run TEXT,created TEXT NOT NULL, request TEXT, UNIQUE(owner,request));
    CREATE INDEX IF NOT EXISTS dream_queue ON dream_sources(owner,category,state);
    CREATE INDEX IF NOT EXISTS dream_run ON dream_sources(owner,run);
    UPDATE dream_sources SET state='held' WHERE state='running';
    `)
	if err != nil {
		return nil, err
	}
	return &Store{db}, nil
}

// An eligible chat is tracked by reference from acceptance through success.
// A change in consent while it is running drops the reference.
func (s *Store) EnableCapture() error {
	_, err := s.DB.Exec(`
    CREATE TRIGGER IF NOT EXISTS revoke_capture AFTER UPDATE OF body ON policies
    WHEN NOT COALESCE(json_extract(NEW.body,'$.collect_chats'),0)
    BEGIN
        DELETE FROM dream_sources WHERE owner=NEW.owner AND chat IS NOT NULL AND state!='processed';
    END;
    CREATE TRIGGER IF NOT EXISTS collect_chat_start AFTER INSERT ON records
    WHEN NEW.kind='chat' AND NEW.state='running'
        AND COALESCE(json_extract(CAST(NEW.body AS TEXT),'$.temporary'),0)=0
        AND EXISTS(SELECT 1 FROM policies WHERE owner=NEW.owner
            AND json_extract(body,'$.enabled') AND NOT json_extract(body,'$.paused')
            AND json_extract(body,'$.dream_enabled') AND json_extract(body,'$.collect_chats')
            AND json_extract(body,'$.routes.memory.limit')>0)
    BEGIN
        INSERT INTO dream_sources(id,owner,category,chat,state,created)
        VALUES(lower(hex(randomblob(16))),NEW.owner,'memory',NEW.id,'waiting',
        json_extract(CAST(NEW.body AS TEXT),'$.created_at'));
    END;
    CREATE TRIGGER IF NOT EXISTS collect_chat_finish AFTER UPDATE OF state ON records
    WHEN NEW.kind='chat' AND OLD.state='running' AND NEW.state!='running'
    BEGIN
        UPDATE dream_sources SET state='queued'
        WHERE chat=NEW.id AND state='waiting' AND NEW.state='succeeded'
        AND length(CAST(json_extract(CAST(NEW.body AS TEXT),'$.prompt') AS BLOB))<=8000
        AND EXISTS(SELECT 1 FROM policies WHERE owner=NEW.owner
            AND json_extract(body,'$.enabled') AND NOT json_extract(body,'$.paused')
            AND json_extract(body,'$.dream_enabled') AND json_extract(body,'$.collect_chats'));
        DELETE FROM dream_sources WHERE chat=NEW.id AND state='waiting';
    END;`)
	return err
}

func clean(text string, limit int) (string, error) {
	text = strings.TrimSpace(text)
	if text == "" || !utf8.ValidString(text) || len(text) > limit || strings.ContainsRune(text, 0) || credential.MatchString(text) {
		return "", Invalid
	}
	return text, nil
}

// Index word tokens and adjacent Chinese characters without a separate vector
// database. Bound both the number of terms and the final context size.
func terms(text string, limit int) []string {
	seen := map[string]bool{}
	out := []string{}
	add := func(word string) {
		if len(out) < limit && len(word) > 1 && len(word) <= 96 && !seen[word] {
			seen[word] = true
			out = append(out, word)
		}
	}
	var prev rune
	var word strings.Builder
	for _, r := range strings.ToLower(text) {
		if len(out) >= limit {
			break
		}
		if unicode.Is(unicode.Han, r) {
			add(word.String())
			word.Reset()
			if prev != 0 {
				add(string([]rune{prev, r}))
			}
			prev = r
		} else {
			prev = 0
			if unicode.IsLetter(r) || unicode.IsNumber(r) {
				word.WriteRune(r)
			} else {
				add(word.String())
				word.Reset()
			}
		}
	}
	add(word.String())
	return out
}
func index(tx *sql.Tx, e Entry) error {
	if _, err := tx.Exec("DELETE FROM memory_terms WHERE id=?", e.ID); err != nil {
		return err
	}
	stmt, err := tx.Prepare("INSERT INTO memory_terms(term,id) VALUES(?,?)")
	if err != nil {
		return err
	}
	defer stmt.Close()
	for _, term := range terms(e.Text, 512) {
		if _, err = stmt.Exec(term, e.ID); err != nil {
			return err
		}
	}
	return nil
}

// Save is reserved for an explicit user action. Generated candidates use Draft.
func (s *Store) Save(owner, id string, x Edit) (Entry, error) {
	var e Entry
	body, err := clean(x.Text, 8000)
	if err != nil {
		return e, err
	}
	tx, err := s.DB.Begin()
	if err != nil {
		return e, err
	}
	defer tx.Rollback()
	e = Entry{ID: id, Text: body, State: "confirmed", Version: x.Version + 1, Category: "memory", Updated: storage.Now()}
	if id == "" {
		if x.Version != 0 {
			return e, Invalid
		}
		e.ID = storage.ID()
		_, err = tx.Exec("INSERT INTO memories(id,owner,category,body,state,version,updated) VALUES(?,?,?,?,?,?,?)", e.ID, owner, e.Category, body, e.State, e.Version, e.Updated)
	} else {
		var version int
		err = tx.QueryRow("SELECT category,version,COALESCE(run,'') FROM memories WHERE id=? AND owner=?", id, owner).Scan(&e.Category, &version, &e.Run)
		if err != nil {
			return e, err
		}
		if version != x.Version {
			return e, Conflict
		}
		_, err = tx.Exec("UPDATE memories SET body=?,state=?,version=?,updated=? WHERE id=? AND owner=?", body, e.State, e.Version, e.Updated, id, owner)
	}
	if err != nil {
		return e, err
	}
	if err = index(tx, e); err != nil {
		return e, err
	}
	return e, tx.Commit()
}

func Draft(tx *sql.Tx, owner, run, category, text string) error {
	body, err := clean(text, 8000)
	if err != nil {
		return err
	}
	_, err = tx.Exec("INSERT INTO memories(id,owner,category,body,state,version,updated,run) VALUES(?,?,?,?,'pending',1,?,?)", storage.ID(), owner, category, body, storage.Now(), run)
	return err
}

func (s *Store) List(owner, q string) ([]Entry, error) {
	if len(q) > 512 {
		return nil, Invalid
	}
	rows, err := s.DB.Query(`SELECT id,category,body,state,version,updated,COALESCE(run,'') FROM memories
      WHERE owner=? AND instr(lower(body),lower(?))>0 ORDER BY updated DESC,rowid DESC LIMIT 100`, owner, strings.TrimSpace(q))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Entry{}
	for rows.Next() {
		var e Entry
		if err = rows.Scan(&e.ID, &e.Category, &e.Text, &e.State, &e.Version, &e.Updated, &e.Run); err != nil {
			return nil, err
		}
		out = append(out, e)
	}
	return out, rows.Err()
}

func Recall(db *sql.DB, owner, query string) ([]string, error) {
	tokens := terms(query, 64)
	out := []string{}
	if len(tokens) == 0 {
		return out, nil
	}
	keys, _ := json.Marshal(tokens)
	rows, err := db.Query(`SELECT m.body FROM memory_terms t JOIN memories m ON m.id=t.id
        WHERE m.owner=? AND m.state='confirmed' AND t.term IN (SELECT value FROM json_each(?))
        GROUP BY m.id ORDER BY count(*) DESC,m.updated DESC,m.rowid DESC LIMIT 4`, owner, string(keys))
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var body string
		if err = rows.Scan(&body); err != nil {
			return nil, err
		}
		runes := []rune(body)
		out = append(out, string(runes[:min(300, len(runes))]))
	}
	return out, rows.Err()
}
