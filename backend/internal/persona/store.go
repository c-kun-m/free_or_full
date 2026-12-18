// Package persona separates user-selected style, proposed changes and
// assistant viewpoints from factual memories and tool permissions.
package persona

import (
	"database/sql"
	"encoding/json"
	"errors"
	"slices"
	"strings"
	"time"
)

var Invalid = errors.New("invalid persona setting")
var Conflict = errors.New("persona version changed")
var dimensions = []string{"warmth", "detail", "independence", "initiative"}

type Settings struct {
	Version  int             `json:"version"`
	Enabled  bool            `json:"enabled"`
	Growth   bool            `json:"growth"`
	Opinions bool            `json:"opinions"`
	Base     map[string]int  `json:"base"`
	Locks    map[string]bool `json:"locks"`
}
type Event struct {
	ID      string `json:"id"`
	Kind    string `json:"kind"`
	Source  string `json:"source_id"`
	Run     string `json:"run_id"`
	State   string `json:"state"`
	Axis    string `json:"axis,omitempty"`
	Delta   int    `json:"delta,omitempty"`
	Title   string `json:"title"`
	Basis   string `json:"basis"`
	Counter string `json:"counter,omitempty"`
	Created int64  `json:"created_ms"`
	Updated int64  `json:"updated_ms"`
}

type State struct {
	Settings Settings       `json:"settings"`
	Current  map[string]int `json:"current"`
	Events   []Event        `json:"events"`
	Mood     string         `json:"mood"`
	Until    int64          `json:"mood_until_ms,omitempty"`
}

type Command struct {
	Version int    `json:"version"`
	ID      string `json:"id,omitempty"`
	Action  string `json:"action"`
}

type Store struct{ db *sql.DB }

func Open(db *sql.DB) (*Store, error) {
	_, err := db.Exec(`
    CREATE TABLE IF NOT EXISTS personas(
      owner TEXT PRIMARY KEY REFERENCES devices(id),version INTEGER NOT NULL,settings TEXT NOT NULL
    );
    CREATE TABLE IF NOT EXISTS persona_events(
      id TEXT PRIMARY KEY,owner TEXT NOT NULL REFERENCES personas(owner) ON DELETE CASCADE,
      kind TEXT NOT NULL,source TEXT NOT NULL REFERENCES dream_sources(id) ON DELETE CASCADE,
      run TEXT NOT NULL,axis TEXT NOT NULL,delta INTEGER NOT NULL,state TEXT NOT NULL,
      title TEXT NOT NULL,basis TEXT NOT NULL,counter TEXT NOT NULL,created INTEGER NOT NULL,updated INTEGER NOT NULL,
      UNIQUE(owner,source,kind,axis)
    );
    CREATE INDEX IF NOT EXISTS persona_owner ON persona_events(owner,state,updated);
    CREATE INDEX IF NOT EXISTS persona_source ON persona_events(source);
    CREATE INDEX IF NOT EXISTS persona_run ON persona_events(owner,run);
    CREATE TRIGGER IF NOT EXISTS persona_source_removed AFTER DELETE ON persona_events BEGIN
        UPDATE personas SET version=version+1 WHERE owner=OLD.owner;
    END;
    CREATE TRIGGER IF NOT EXISTS persona_batch_removed AFTER DELETE ON memories WHEN OLD.run IS NOT NULL BEGIN
        DELETE FROM persona_events WHERE owner=OLD.owner AND run=OLD.run AND kind='opinion';
    END;
    `)
	if err != nil {
		return nil, err
	}
	return &Store{db: db}, nil
}

func standard() Settings {
	return Settings{Base: map[string]int{"warmth": 2, "detail": 2, "independence": 3, "initiative": 1}, Locks: map[string]bool{}}
}
func (c Settings) valid() bool {
	if c.Version < 0 || len(c.Base) != len(dimensions) || !c.Enabled && (c.Growth || c.Opinions) {
		return false
	}
	for _, axis := range dimensions {
		n, ok := c.Base[axis]
		if !ok || n < 0 || n > 4 {
			return false
		}
	}
	for k := range c.Locks {
		if !slices.Contains(dimensions, k) {
			return false
		}
	}
	return true
}

type query interface{ QueryRow(string, ...any) *sql.Row }

func read(q query, owner string) (Settings, error) {
	var version int
	var raw []byte
	err := q.QueryRow("SELECT version,settings FROM personas WHERE owner=?", owner).Scan(&version, &raw)
	if errors.Is(err, sql.ErrNoRows) {
		return standard(), nil
	}
	if err != nil {
		return Settings{}, err
	}
	var c Settings
	if err = json.Unmarshal(raw, &c); err != nil {
		return Settings{}, err
	}
	c.Version = version
	if !c.valid() {
		return Settings{}, Invalid
	}
	return c, nil
}
func (s *Store) Settings(owner string) (Settings, error) { return read(s.db, owner) }
func put(tx *sql.Tx, owner string, c Settings) error {
	if c.Locks == nil {
		c.Locks = map[string]bool{}
	}
	raw, err := json.Marshal(c)
	if err != nil {
		return err
	}
	_, err = tx.Exec(`INSERT INTO personas(owner,version,settings) VALUES(?,1,?)
          ON CONFLICT(owner) DO UPDATE SET version=version+1,settings=excluded.settings`, owner, string(raw))
	return err
}

func (s *Store) Save(owner string, c Settings, now time.Time) (State, error) {
	if !c.valid() {
		return State{}, Invalid
	}
	tx, err := s.db.Begin()
	if err != nil {
		return State{}, err
	}
	defer tx.Rollback()
	old, err := read(tx, owner)
	if err != nil {
		return State{}, err
	}
	if old.Version != c.Version {
		return State{}, Conflict
	}
	if err = put(tx, owner, c); err != nil {
		return State{}, err
	}
	for _, axis := range dimensions {
		// Changing the user's baseline replaces older adjustments on just
		// this dimension. A lock blocks all new proposals for that dimension.
		if old.Locks[axis] && c.Locks[axis] && old.Base[axis] != c.Base[axis] {
			return State{}, Conflict
		}
		if old.Base[axis] != c.Base[axis] {
			_, err = tx.Exec(`UPDATE persona_events SET state='superseded',updated=? WHERE owner=? AND axis=? AND kind='style' AND state IN ('accepted','pending')`, now.UnixMilli(), owner, axis)
		} else if c.Locks[axis] || !c.Growth {
			_, err = tx.Exec(`UPDATE persona_events SET state='dismissed',updated=? WHERE owner=? AND axis=? AND kind='style' AND state='pending'`, now.UnixMilli(), owner, axis)
		}
		if err != nil {
			return State{}, err
		}
	}
	if !c.Opinions {
		if _, err = tx.Exec(`UPDATE persona_events SET state='dismissed',updated=? WHERE owner=? AND kind='opinion' AND state='pending'`, now.UnixMilli(), owner); err != nil {
			return State{}, err
		}
	}
	result, err := load(tx, owner, now, true)
	if err != nil {
		return State{}, err
	}
	return result, tx.Commit()
}
func (s *Store) Get(owner string, now time.Time) (State, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return State{}, err
	}
	defer tx.Rollback()
	return load(tx, owner, now, true)
}

const selectEvent = `SELECT id,kind,source,run,state,axis,delta,title,basis,counter,created,updated FROM persona_events `

func event(row interface{ Scan(...any) error }) (Event, error) {
	var e Event
	err := row.Scan(&e.ID, &e.Kind, &e.Source, &e.Run, &e.State, &e.Axis, &e.Delta, &e.Title, &e.Basis, &e.Counter, &e.Created, &e.Updated)
	return e, err
}

func load(tx *sql.Tx, owner string, now time.Time, history bool) (State, error) {
	c, err := read(tx, owner)
	if err != nil {
		return State{}, err
	}
	state := State{Settings: c, Current: map[string]int{}, Events: []Event{}, Mood: "steady"}
	for _, axis := range dimensions {
		state.Current[axis] = c.Base[axis]
	}
	if c.Version == 0 || !history && !c.Enabled {
		return state, nil
	}
	rows, err := tx.Query(`SELECT axis,sum(delta),max(updated) FROM persona_events
      WHERE owner=? AND kind='style' AND state='accepted' GROUP BY axis`, owner)
	if err != nil {
		return State{}, err
	}
	for rows.Next() {
		var axis string
		var delta int
		var touched int64
		if err = rows.Scan(&axis, &delta, &touched); err != nil {
			rows.Close()
			return State{}, err
		}
		state.Current[axis] = max(0, min(4, c.Base[axis]+delta))
		until := touched + int64(6*time.Hour/time.Millisecond)
		if c.Enabled && c.Growth && delta != 0 && until > now.UnixMilli() && until > state.Until {
			state.Mood = map[string]string{"warmth": "attentive", "detail": "focused", "independence": "reflective", "initiative": "curious"}[axis]
			state.Until = until
		}
	}
	if err = rows.Err(); err != nil {
		rows.Close()
		return State{}, err
	}
	rows.Close()
	if !history {
		return state, nil
	}
	rows, err = tx.Query(selectEvent+`WHERE owner=? ORDER BY state='pending' DESC,state='accepted' DESC,updated DESC,rowid DESC LIMIT 80`, owner)
	if err != nil {
		return State{}, err
	}
	defer rows.Close()
	for rows.Next() {
		e, err := event(rows)
		if err != nil {
			return State{}, err
		}
		state.Events = append(state.Events, e)
	}
	return state, rows.Err()
}

func (s *Store) Change(owner string, cmd Command, now time.Time) (State, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return State{}, err
	}
	defer tx.Rollback()
	state, err := load(tx, owner, now, false)
	if err != nil {
		return State{}, err
	}
	c := state.Settings
	if c.Version != cmd.Version {
		return State{}, Conflict
	}
	if cmd.Action == "reset" {
		if _, err = tx.Exec("DELETE FROM persona_events WHERE owner=?", owner); err != nil {
			return State{}, err
		}
		if err = put(tx, owner, standard()); err != nil {
			return State{}, err
		}
	} else {
		e, err := event(tx.QueryRow(selectEvent+"WHERE owner=? AND id=?", owner, cmd.ID))
		if err != nil {
			return State{}, err
		}
		var after string
		switch cmd.Action {
		case "accept":
			if !c.Enabled || e.State != "pending" || e.Kind == "opinion" && !c.Opinions || e.Kind == "style" && (!c.Growth || c.Locks[e.Axis]) {
				return State{}, Conflict
			}
			if e.Kind == "style" {
				n := state.Current[e.Axis] + e.Delta
				if n < 0 || n > 4 {
					return State{}, Conflict
				}
			}
			after = "accepted"
		case "decline":
			if e.State != "pending" {
				return State{}, Conflict
			}
			after = "dismissed"
		case "revert":
			if e.State != "accepted" || e.Kind == "style" && c.Locks[e.Axis] {
				return State{}, Conflict
			}
			after = "reverted"
		default:
			return State{}, Invalid
		}
		if _, err = tx.Exec("UPDATE persona_events SET state=?,updated=? WHERE id=? AND owner=?", after, now.UnixMilli(), e.ID, owner); err != nil {
			return State{}, err
		}
		if _, err = tx.Exec("UPDATE personas SET version=version+1 WHERE owner=?", owner); err != nil {
			return State{}, err
		}
	}
	after, err := load(tx, owner, now, true)
	if err != nil {
		return State{}, err
	}
	return after, tx.Commit()
}

// The only data added to a normal chat is selected from these fixed strings.
// User feedback, opinions, evidence, chats and source documents never enter
// this prompt. It confers no permission to act and has no effect on quotas.
func (s *Store) Style(owner string, now time.Time) (string, error) {
	tx, err := s.db.Begin()
	if err != nil {
		return "", err
	}
	defer tx.Rollback()
	v, err := load(tx, owner, now, false)
	if err != nil || !v.Settings.Enabled {
		return "", err
	}
	phrases := map[string][5]string{
		"warmth":       {"语气客观", "保持礼貌克制", "自然友好", "语气温和，先回应感受", "积极表达关心，不夸大感受"},
		"detail":       {"只答要点", "简要回答", "按需解释", "给出理由和例子", "展开关键步骤和依据"},
		"independence": {"陈述事实", "区分事实与偏好", "讲明分歧和理由", "给出独立判断并说明依据", "主动检查反例和不确定性，有不同意见时直接说明"},
		"initiative":   {"仅回答当前问题", "有必要时提示下一步", "可以给出一项建议", "指出相关选项和风险", "主动提供一个可验证的下一步"},
	}
	var parts []string
	for _, axis := range dimensions {
		parts = append(parts, phrases[axis][v.Current[axis]])
	}
	if tone := map[string]string{"attentive": "注意对方当前的感受", "focused": "先聚焦当前问题", "reflective": "留意反例", "curious": "指出仍需确认的点"}[v.Mood]; tone != "" {
		parts = append(parts, tone)
	}
	return "对话风格偏好：" + strings.Join(parts, "，") + "。保持事实准确，不虚构感情、记忆、执行或授权。风格偏好不改变工具权限。", nil
}
