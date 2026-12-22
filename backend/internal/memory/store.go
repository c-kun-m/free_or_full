// Package memory keeps confirmed facts separate from unreviewed model output.
// All retrieval is scoped to one paired device. No network is required.
package memory

import (
	"context"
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
var credential = regexp.MustCompile(`(?i)((?:^|[^a-z0-9_])sk-[a-z0-9_-]{12,}|bearer\s+[a-z0-9._-]{10,}|-----BEGIN .{0,24}PRIVATE KEY-----)`)

type Store struct{ DB *sql.DB }
type Entry struct {
	Profile    Profile `json:"profile"`
	Locked     bool    `json:"locked"`
	Archived   bool    `json:"archived"`
	ClaimKey   string  `json:"claim_key,omitempty"`
	ClaimValue string  `json:"claim_value,omitempty"`
	Contested  bool    `json:"contested"`
	Duplicate  bool    `json:"duplicate"`
	ID         string  `json:"id"`
	Category   string  `json:"category"`
	Text       string  `json:"text"`
	State      string  `json:"state"`
	Version    int     `json:"version"`
	Updated    string  `json:"updated_at"`
	Run        string  `json:"run_id,omitempty"`
	LocalOnly  bool    `json:"local_only,omitempty"`
}
type Edit struct {
	Profile *Profile `json:"profile,omitempty"`
	Text    string   `json:"text"`
	Version int      `json:"version"`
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
        run TEXT UNIQUE,local_only INTEGER NOT NULL DEFAULT 0);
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
	if err = initIndex(db); err != nil {
		return nil, err
	}
	return &Store{db}, nil
}

// Partition postings by device so a rare query doesn't visit every memory, or
// every other device's matches. Keep the old index intact if migration fails.
func initIndex(db *sql.DB) error {
	tx, err := db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var hasScope bool
	if err = tx.QueryRow("SELECT EXISTS(SELECT 1 FROM pragma_table_info('memories') WHERE name='local_only')").Scan(&hasScope); err != nil {
		return err
	}
	if !hasScope {
		// Pre-library versions never created a library-derived memory.
		if _, err = tx.Exec("ALTER TABLE memories ADD COLUMN local_only INTEGER NOT NULL DEFAULT 0"); err != nil {
			return err
		}
	}
	var legacy bool
	if err = tx.QueryRow(`SELECT count(*)>0 AND count(*) FILTER(WHERE name='owner')=0 FROM pragma_table_info('memory_terms')`).Scan(&legacy); err != nil {
		return err
	}
	if legacy {
		if _, err = tx.Exec("ALTER TABLE memory_terms RENAME TO memory_terms_legacy"); err != nil {
			return err
		}
	}
	// Scanning the ascending index backwards orders both updated and rowid
	// descending, including multiple writes in the same millisecond.
	if _, err = tx.Exec(`
	    DROP INDEX IF EXISTS memory_recent;
	    CREATE INDEX IF NOT EXISTS memory_chronology ON memories(owner,updated);
	    CREATE TABLE IF NOT EXISTS memory_terms(
	        owner TEXT NOT NULL DEFAULT '', term TEXT NOT NULL,
	        id TEXT NOT NULL REFERENCES memories(id) ON DELETE CASCADE,
	        PRIMARY KEY(owner,term,id)) WITHOUT ROWID;`); err != nil {
		return err
	}
	if legacy {
		if _, err = tx.Exec(`INSERT INTO memory_terms(owner,term,id)
		    SELECT m.owner,t.term,t.id FROM memory_terms_legacy t JOIN memories m ON t.id=m.id
		    WHERE m.state='confirmed';
		    DROP TABLE memory_terms_legacy;`); err != nil {
			return err
		}
	}
	// Previous applications only provide (term,id). Fill in the partition
	// from the parent in the same statement so a rollback can still save.
	if _, err = tx.Exec(`
	    CREATE INDEX IF NOT EXISTS memory_postings ON memory_terms(id);
	    CREATE TRIGGER IF NOT EXISTS memory_terms_fill_owner AFTER INSERT ON memory_terms
	    WHEN NEW.owner=''
	    BEGIN
	        UPDATE memory_terms SET owner=(
	            SELECT owner FROM memories WHERE id=NEW.id AND state='confirmed')
	        WHERE owner='' AND term=NEW.term AND id=NEW.id;
	    END;`); err != nil {
		return err
	}
	if err = initProfiles(tx); err != nil {
		return err
	}
	if err = initVectorIndex(tx); err != nil {
		return err
	}
	return tx.Commit()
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
	text := e.Text
	if len(e.Profile.Tags) > 0 {
		text = strings.Join(e.Profile.Tags, " ") + " " + text
	}
	keys, _ := json.Marshal(terms(text, 512))
	_, err := tx.Exec(`INSERT INTO memory_terms(owner,term,id)
	    SELECT m.owner,word.value,m.id FROM memories m CROSS JOIN json_each(?) word WHERE m.id=?`, string(keys), e.ID)
	return err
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
	profile := defaults()
	if id == "" {
		if x.Version != 0 {
			return e, Invalid
		}
		e.ID = storage.ID()
		_, err = tx.Exec("INSERT INTO memories(id,owner,category,body,state,version,updated) VALUES(?,?,?,?,?,?,?)", e.ID, owner, e.Category, body, e.State, e.Version, e.Updated)
	} else {
		old, readErr := get(tx, owner, id)
		if readErr != nil {
			return e, readErr
		}
		if old.Locked {
			return e, Locked
		}
		e.Category, e.Run, e.LocalOnly, e.Archived = old.Category, old.Run, old.LocalOnly, old.Archived
		profile = old.Profile
		if old.Version != x.Version {
			return e, Conflict
		}
		_, err = tx.Exec("UPDATE memories SET body=?,state=?,version=?,updated=? WHERE id=? AND owner=?", body, e.State, e.Version, e.Updated, id, owner)
	}
	if err != nil {
		return e, err
	}
	if x.Profile != nil {
		profile = *x.Profile
	}
	if err = saveProfile(tx, owner, &e, profile); err != nil {
		return Entry{}, err
	}
	if err = index(tx, e); err != nil {
		return e, err
	}
	e, err = get(tx, owner, e.ID)
	if err != nil {
		return Entry{}, err
	}
	return e, tx.Commit()
}

func Draft(tx *sql.Tx, owner, run, category, text string, localOnly bool) error {
	body, err := clean(text, 8000)
	if err != nil {
		return err
	}
	entry := Entry{ID: storage.ID(), Text: body}
	_, err = tx.Exec("INSERT INTO memories(id,owner,category,body,state,version,updated,run,local_only) VALUES(?,?,?,?,'pending',1,?,?,?)", entry.ID, owner, category, body, storage.Now(), run, localOnly)
	if err != nil {
		return err
	}
	p := defaults()
	if category == "research" || category == "reflection" {
		p.Kind = "idea"
	}
	return saveProfile(tx, owner, &entry, p)
}

func (s *Store) List(owner, q string) ([]Entry, error) {
	return s.Browse(owner, q, "", 0)
}

// Recall is safe for external or unknown destinations. Confirming or editing
// a library-derived note never expands where it may be sent.
func Recall(db *sql.DB, owner, query string) ([]string, error) {
	return RecallContext(context.Background(), db, owner, query)
}

func RecallContext(ctx context.Context, db *sql.DB, owner, query string) ([]string, error) {
	return recall(ctx, db, owner, query, false)
}

func RecallLocal(db *sql.DB, owner, query string) ([]string, error) {
	return RecallLocalContext(context.Background(), db, owner, query)
}

func RecallLocalContext(ctx context.Context, db *sql.DB, owner, query string) ([]string, error) {
	return recall(ctx, db, owner, query, true)
}

const eligibleSQL = `m.state='confirmed' AND m.archived=0 AND m.tentative=0
    AND (m.expires=0 OR m.expires>unixepoch('subsec')*1000)
    AND ((m.local_only=0 AND m.private=0) OR ?3) AND NOT (` + activeClaim + `)`

func recall(ctx context.Context, db *sql.DB, owner, query string, local bool) ([]string, error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	query = strings.TrimSpace(query)
	tokens := terms(query, 64)
	out := []string{}
	var rows *sql.Rows
	var err error
	if len(tokens) == 0 {
		// A single Chinese character has no bigram. Match a literal keyword
		// without indexing every individual character in all documents.
		word := strings.TrimFunc(query, func(r rune) bool { return unicode.IsSpace(r) || unicode.IsPunct(r) })
		r, n := utf8.DecodeRuneInString(word)
		if n != len(word) || !unicode.Is(unicode.Han, r) {
			return out, nil
		}
		tokens = []string{word}
		rows, err = db.QueryContext(ctx, `SELECT m.body FROM memories m WHERE m.owner=?1 AND `+eligibleSQL+`
            AND instr(m.body,?2)>0 ORDER BY m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 4`, owner, word, local)
	} else {
		keys, _ := json.Marshal(tokens)
		// Conversational prompts often have many extra words that are not
		// present in this owner's index. Both probes ignore absent terms and
		// return only a provably complete top four, up to the same 64 keys
		// used by the exact query below.
		complete, done, e := fullMatches(ctx, db, owner, string(keys), local)
		if e != nil {
			return nil, e
		}
		if !done && len(tokens) > 1 {
			complete, e = uncommonMatches(ctx, db, owner, string(keys), local)
			if e != nil {
				return nil, e
			}
		}
		if done || len(complete) == 4 {
			for _, text := range complete {
				out = append(out, excerpt(text, query, tokens))
			}
			return out, nil
		}
		rows, err = db.QueryContext(ctx, `WITH hits AS (
          SELECT id,count(*) AS score FROM memory_terms
          WHERE owner=?1 AND term IN (SELECT value FROM json_each(?2)) GROUP BY id
        )
        SELECT m.body FROM hits CROSS JOIN memories m ON m.id=hits.id
        WHERE m.owner=?1 AND `+eligibleSQL+`
        ORDER BY hits.score DESC,m.priority DESC,m.updated DESC,m.rowid DESC LIMIT 4`, owner, string(keys), local)
	}
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var body string
		if err = rows.Scan(&body); err != nil {
			return nil, err
		}
		out = append(out, excerpt(body, query, tokens))
	}
	return out, rows.Err()
}

// Center a long excerpt on the phrase or a matched query term, including
// hits beyond character 300. Count Unicode characters, not UTF-8 bytes.
func excerpt(body, query string, tokens []string) string {
	const limit = 300
	if len(body) <= limit || utf8.RuneCountInString(body) <= limit {
		return body
	}
	full := []rune(body)
	folded := strings.ToLower(body)
	needle := strings.ToLower(query)
	pos := strings.Index(folded, needle)
	if pos < 0 || utf8.RuneCountInString(needle) > limit {
		for _, term := range tokens {
			if i := strings.Index(folded, term); i >= 0 {
				needle, pos = term, i
				break
			}
		}
	}
	start := 0
	if pos >= 0 {
		before := (limit - utf8.RuneCountInString(needle)) / 2
		start = min(len(full)-limit, max(0, utf8.RuneCountInString(folded[:pos])-before))
	}
	return string(full[start : start+limit])
}
