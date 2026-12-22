// Package storage owns the new service database. It never opens the legacy data file.
package storage

import (
	"crypto/rand"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"sync"
	"time"

	"github.com/ncruces/go-sqlite3"
	sqlitedriver "github.com/ncruces/go-sqlite3/driver"
)

type Store struct {
	DB                               *sql.DB
	mu                               sync.Mutex
	changed                          chan struct{}
	pending                          bool
	tail                             []notification
	device, get, update, appendEvent *sql.Stmt
}

type notification struct {
	owner string
	event Event
}

// A short coalescing window keeps bursts of partial model output from
// waking every socket for every token. The durable log remains authoritative.
func (s *Store) notify(expected <-chan struct{}) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if expected == s.changed {
		s.publishLocked()
	}
}
func (s *Store) publishLocked() {
	close(s.changed)
	s.changed = make(chan struct{})
	s.pending = false
}

// These settings belong to the physical connection. Even a one-connection
// pool can discard a faulty driver connection and transparently open another.
// Keep schema creation and interrupted-work recovery at process startup only.
func initializeConnection(conn *sqlite3.Conn) error {
	return conn.Exec(`
      PRAGMA locking_mode=EXCLUSIVE;
      PRAGMA journal_mode=WAL;
      PRAGMA synchronous=FULL;
      PRAGMA foreign_keys=ON;`)
}

func Open(path string) (*Store, error) {
	db, err := sqlitedriver.Open(path, initializeConnection)
	if err != nil {
		return nil, err
	}
	// One process owns this local space. A single pinned writer also serializes
	// snapshot reads, permit reservations and mutations from independent devices.
	db.SetMaxOpenConns(1)
	db.SetMaxIdleConns(1)
	_, err = db.Exec(`
      CREATE TABLE IF NOT EXISTS devices (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, digest BLOB UNIQUE NOT NULL, revoked INTEGER NOT NULL DEFAULT 0
      );
      CREATE TABLE IF NOT EXISTS records (
        id TEXT PRIMARY KEY, owner TEXT NOT NULL REFERENCES devices(id), kind TEXT NOT NULL,
        request TEXT NOT NULL, conversation TEXT NOT NULL, state TEXT NOT NULL,
        digest BLOB NOT NULL, version INTEGER NOT NULL, body BLOB NOT NULL,
        UNIQUE(owner,kind,request)
      );
      CREATE INDEX IF NOT EXISTS conversations ON records(owner,kind,conversation);
      CREATE TABLE IF NOT EXISTS stopped_chats (
        owner TEXT NOT NULL REFERENCES devices(id), request TEXT NOT NULL,
        PRIMARY KEY(owner,request)
      ) WITHOUT ROWID;
      CREATE TABLE IF NOT EXISTS events (
        seq INTEGER PRIMARY KEY AUTOINCREMENT, owner TEXT NOT NULL REFERENCES devices(id), body BLOB NOT NULL
      );
      CREATE INDEX IF NOT EXISTS replay ON events(owner,seq);
    ` + bookSchema)
	if err != nil {
		db.Close()
		return nil, err
	}
	s := &Store{DB: db, changed: make(chan struct{})}
	for ptr, q := range map[**sql.Stmt]string{
		&s.device:      "SELECT id FROM devices WHERE digest=? AND revoked=0",
		&s.get:         "SELECT body FROM records WHERE owner=? AND kind=? AND id=?",
		&s.update:      "UPDATE records SET body=?,state=?,version=? WHERE id=? AND owner=? AND kind=? AND version=?",
		&s.appendEvent: "INSERT INTO events(owner,body) VALUES(?,?)",
	} {
		if *ptr, err = db.Prepare(q); err != nil {
			db.Close()
			return nil, err
		}
	}
	if err = s.recoverInterrupted(); err != nil {
		db.Close()
		return nil, err
	}
	return s, nil
}

func ID() string {
	var b [16]byte
	rand.Read(b[:])
	b[6] = b[6]&15 | 64
	b[8] = b[8]&63 | 128
	h := hex.EncodeToString(b[:])
	return h[:8] + "-" + h[8:12] + "-" + h[12:16] + "-" + h[16:20] + "-" + h[20:]
}
func Now() string { return time.Now().UTC().Format("2006-01-02T15:04:05.000Z") }

type Command struct {
	RequestID       string   `json:"request_id"`
	Prompt          string   `json:"prompt"`
	ModelID         string   `json:"model_id,omitempty"`
	UseMemory       bool     `json:"use_memory,omitempty"`
	MemoryIndex     string   `json:"memory_index,omitempty"`
	MemorySelection []string `json:"memory_selection,omitempty"`
	FocusedMemory   bool     `json:"focused_memory,omitempty"`
	EmbeddingModel  string   `json:"embedding_model,omitempty"`
	Temporary       bool     `json:"temporary,omitempty"`
	ConversationID  string   `json:"conversation_id"`
}
type Approval struct {
	ID          string `json:"id"`
	Method      string `json:"method"`
	Description string `json:"description"`
	Expires     string `json:"expires_at"`
}
type Task struct {
	Truncated bool      `json:"output_truncated"`
	Progress  *string   `json:"progress"`
	Thread    *string   `json:"thread_id"`
	Turn      *string   `json:"turn_id"`
	Approval  *Approval `json:"approval"`
}

// RecallSource identifies an authorized excerpt without persisting another
// plaintext copy in the chat event history.
type RecallSource struct {
	ID      string `json:"id"`
	Version int    `json:"version"`
	Part    int    `json:"part"`
}

type Chat struct {
	RecallSources []RecallSource `json:"recall_sources,omitempty"`
	TaskIDs       []string       `json:"task_ids"`
	HasImage      bool           `json:"has_image,omitempty"`
	RecallRoute   string         `json:"recall_route,omitempty"`
	InputTokens   int64          `json:"input_tokens,omitempty"`
	OutputTokens  int64          `json:"output_tokens,omitempty"`
}
type Record struct {
	Command
	ID      string  `json:"id"`
	Device  string  `json:"device_id"`
	Status  string  `json:"status"`
	Output  string  `json:"output"`
	Error   *string `json:"error"`
	Created string  `json:"created_at"`
	Updated string  `json:"updated_at"`
	Version int     `json:"version"`
	*Chat
	*Task
}

func (r Record) Kind() string {
	if r.Task != nil {
		return "task"
	}
	return "chat"
}

type Payload struct {
	TaskID  string `json:"task_id,omitempty"`
	ChatID  string `json:"chat_id,omitempty"`
	Status  string `json:"status"`
	Version int    `json:"version"`
}
type Event struct {
	Protocol int     `json:"protocol_version"`
	ID       string  `json:"event_id"`
	Seq      int64   `json:"event_seq"`
	Type     string  `json:"type"`
	Time     string  `json:"occurred_at"`
	Payload  Payload `json:"payload"`
}
type Snapshot struct {
	Tasks  []Record `json:"tasks"`
	Chats  []Record `json:"chats"`
	Cursor int64    `json:"cursor"`
}

func (s *Store) Changes() <-chan struct{} {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.changed
}

// Save commits the next version and its invalidation atomically. A stale
// callback cannot turn a cancelled response into a successful response.
func (s *Store) Save(r *Record, digest []byte) error {
	tx, err := s.DB.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	next := *r
	next.Version++
	next.Updated = Now()
	body, err := json.Marshal(next)
	if err != nil {
		return err
	}
	if r.Version == 0 {
		_, err = tx.Exec("INSERT INTO records(id,owner,kind,request,conversation,state,digest,version,body) VALUES(?,?,?,?,?,?,?,?,?)",
			r.ID, r.Device, r.Kind(), r.RequestID, r.ConversationID, r.Status, digest, next.Version, body)
	} else {
		var result sql.Result
		result, err = tx.Stmt(s.update).Exec(body, r.Status, next.Version, r.ID, r.Device, r.Kind(), r.Version)
		if err == nil {
			n, e := result.RowsAffected()
			if e != nil {
				return e
			}
			if n != 1 {
				return errors.New("record version conflict")
			}
		}
	}
	if err != nil {
		return err
	}
	payload := Payload{Status: r.Status, Version: next.Version}
	if r.Task != nil {
		payload.TaskID = r.ID
	} else {
		payload.ChatID = r.ID
	}
	e := Event{Protocol: 1, ID: ID(), Type: r.Kind() + ".updated", Time: next.Updated, Payload: payload}
	event, err := json.Marshal(e)
	if err != nil {
		return err
	}
	result, err := tx.Stmt(s.appendEvent).Exec(r.Device, event)
	if err != nil {
		return err
	}
	if e.Seq, err = result.LastInsertId(); err != nil {
		return err
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if err = tx.Commit(); err != nil {
		return err
	}
	*r = next
	s.tail = append(s.tail, notification{r.Device, e})
	if len(s.tail) > 128 {
		s.tail = s.tail[1:]
	}
	if next.Version == 1 {
		// A new turn can wake listeners now. If this overtakes the pending
		// coalescing timer it also publishes all earlier committed versions.
		s.publishLocked()
	} else if !s.pending {
		s.pending = true
		expected := s.changed
		time.AfterFunc(12*time.Millisecond, func() { s.notify(expected) })
	}
	return nil
}

func (s *Store) Authenticate(digest []byte) (owner string, err error) {
	err = s.device.QueryRow(digest).Scan(&owner)
	return
}

func (s *Store) Get(owner, kind, id string) (r Record, err error) {
	var b []byte
	err = s.get.QueryRow(owner, kind, id).Scan(&b)
	if err == nil {
		err = json.Unmarshal(b, &r)
	}
	return
}
func (s *Store) ByRequest(owner, kind, request string) (r Record, digest []byte, err error) {
	var b []byte
	err = s.DB.QueryRow("SELECT body,digest FROM records WHERE owner=? AND kind=? AND request=?", owner, kind, request).Scan(&b, &digest)
	if err == nil {
		err = json.Unmarshal(b, &r)
	}
	return
}
func (s *Store) HasConversation(owner, kind, id string) error {
	var one int
	return s.DB.QueryRow("SELECT 1 FROM records WHERE owner=? AND kind=? AND conversation=? LIMIT 1", owner, kind, id).Scan(&one)
}

// Recent returns only an uninterrupted suffix for the chosen recipient.
// A model switch starts with no context, even when the UI reuses a thread.
func (s *Store) Recent(owner, conversation, model string) ([]Record, error) {
	records, err := list(s.DB.Query(`SELECT body FROM records WHERE owner=? AND kind='chat'
        AND conversation=? AND state='succeeded' ORDER BY rowid DESC LIMIT 6`, owner, conversation))
	if err != nil {
		return nil, err
	}
	remaining := 24000
	for i, record := range records {
		remaining -= len(record.Prompt) + len(record.Output)
		if record.Temporary || record.UseMemory || record.ModelID != model || remaining < 0 {
			records = records[:i]
			break
		}
	}
	slices.Reverse(records)
	return records, nil
}
func list(rows *sql.Rows, err error) ([]Record, error) {
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Record{}
	for rows.Next() {
		var b []byte
		var r Record
		if err = rows.Scan(&b); err != nil {
			return nil, err
		}
		if err = json.Unmarshal(b, &r); err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}
func (s *Store) Snapshot(owner string) (Snapshot, error) {
	var v Snapshot
	tx, err := s.DB.Begin()
	if err != nil {
		return v, err
	}
	defer tx.Rollback()
	const latest = "SELECT body FROM records WHERE owner=? AND kind=? ORDER BY rowid DESC LIMIT 100"
	if v.Tasks, err = list(tx.Query(latest, owner, "task")); err != nil {
		return v, err
	}
	if v.Chats, err = list(tx.Query(latest, owner, "chat")); err != nil {
		return v, err
	}
	err = tx.QueryRow("SELECT COALESCE(MAX(seq),0) FROM events WHERE owner=?", owner).Scan(&v.Cursor)
	return v, err
}
func (s *Store) Events(owner string, after int64) ([]Event, error) {
	// For live subscribers avoid one database read per connection per event.
	s.mu.Lock()
	if len(s.tail) > 0 && after >= s.tail[0].event.Seq-1 {
		out := []Event{}
		for _, n := range s.tail {
			if n.owner == owner && n.event.Seq > after {
				out = append(out, n.event)
				if len(out) == 100 {
					break
				}
			}
		}
		s.mu.Unlock()
		return out, nil
	}
	s.mu.Unlock()
	rows, err := s.DB.Query("SELECT seq,body FROM events WHERE owner=? AND seq>? ORDER BY seq LIMIT 100", owner, after)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []Event{}
	for rows.Next() {
		var e Event
		var b []byte
		var seq int64
		if err = rows.Scan(&seq, &b); err != nil {
			return nil, err
		}
		if err = json.Unmarshal(b, &e); err != nil {
			return nil, err
		}
		e.Seq = seq
		out = append(out, e)
	}
	return out, rows.Err()
}
func (s *Store) recoverInterrupted() error {
	rows, err := list(s.DB.Query("SELECT body FROM records WHERE state IN ('running','queued','waiting_approval','cancel_requested')"))
	if err != nil {
		return err
	}
	for _, r := range rows {
		msg := "服务重启，本轮回答已停止。"
		r.Status = "cancelled"
		if r.Task != nil {
			msg = "服务重启，任务结果需要核对，未自动重试。"
			r.Status = "unknown"
			r.Approval = nil
			r.Progress = nil
		}
		r.Error = &msg
		if err := s.Save(&r, nil); err != nil {
			return fmt.Errorf("recover %s: %w", r.ID, err)
		}
	}
	return nil
}
