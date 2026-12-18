// Package budget enforces local and simulated request and elapsed-time limits.
// Each paired device is a separate space until explicit user linking exists.
package budget

import (
	"database/sql"
	"encoding/json"
	"errors"
	"slices"
	"time"
)

var (
	Invalid  = errors.New("invalid background policy")
	Conflict = errors.New("stale policy version or duplicate attempt")
)

const (
	Economy  = "demo-economy"
	Research = "demo-reasoning"
)

type Route struct {
	Limit int    `json:"limit"`
	Model string `json:"model"`
}
type Policy struct {
	ToolCaps
	USDPriceID   string           `json:"usd_price_id,omitempty"`
	DailyCents   int64            `json:"daily_cents,omitempty"`
	MonthlyCents int64            `json:"monthly_cents,omitempty"`
	Version      int              `json:"version"`
	Enabled      bool             `json:"enabled"`
	Paused       bool             `json:"paused"`
	DreamEnabled bool             `json:"dream_enabled"`
	DreamAt      string           `json:"dream_at"`
	SuggestGoals bool             `json:"suggest_goals"`
	CollectChats bool             `json:"collect_chats"`
	Daily        int              `json:"daily"`
	Weekly       int              `json:"weekly"`
	PerRun       int              `json:"per_run"`
	DailySeconds int              `json:"daily_seconds"`
	RunSeconds   int              `json:"run_seconds"`
	Routes       map[string]Route `json:"routes"`
	ModelLimits  map[string]int   `json:"model_limits"`
	CloudChats   bool             `json:"cloud_chats,omitempty"`
	PriceID      string           `json:"price_id,omitempty"`
	DailyFen     int64            `json:"daily_fen,omitempty"`
	MonthlyFen   int64            `json:"monthly_fen,omitempty"`
	LibraryDaily int              `json:"library_daily"`
}

func Preset(name string) (Policy, error) {
	var daily, weekly, perRun, seconds, run, organize, reflect, study int
	switch name {
	case "off":
	case "light":
		daily, weekly, perRun, seconds, run, organize, reflect, study = 4, 20, 1, 300, 90, 3, 1, 0
	case "standard":
		daily, weekly, perRun, seconds, run, organize, reflect, study = 12, 60, 3, 900, 180, 6, 4, 2
	case "deep":
		daily, weekly, perRun, seconds, run, organize, reflect, study = 30, 150, 6, 2700, 480, 10, 8, 12
	default:
		return Policy{}, Invalid
	}
	return Policy{DreamAt: "02:00", Enabled: daily > 0, Daily: daily, Weekly: weekly, PerRun: perRun, DailySeconds: seconds, RunSeconds: run,
		Routes:      map[string]Route{"memory": {organize, Economy}, "reflection": {reflect, Economy}, "research": {study, Research}},
		ModelLimits: map[string]int{Economy: daily, Research: daily}}, nil
}

func (p Policy) validate() error { return p.validateFor([]string{Economy, Research}) }
func (p Policy) validateFor(models []string) error {
	if p.DreamAt != "" || p.DreamEnabled {
		at, err := time.Parse("15:04", p.DreamAt)
		if err != nil || at.Format("15:04") != p.DreamAt {
			return Invalid
		}
	}
	if (p.CollectChats || p.SuggestGoals) && !p.DreamEnabled || p.DreamEnabled && !p.Enabled {
		return Invalid
	}
	if p.Daily < 0 || p.Daily > 10000 || p.Weekly < 0 || p.Weekly > 70000 || p.PerRun < 0 || p.PerRun > 100 ||
		p.DailySeconds < 0 || p.DailySeconds > 86400 || p.RunSeconds < 0 || p.RunSeconds > p.DailySeconds {
		return Invalid
	}
	if p.Enabled && (p.Daily == 0 || p.Weekly == 0 || p.PerRun == 0 || p.RunSeconds == 0) {
		return Invalid
	}
	if len(p.Routes) != 3 || len(models) == 0 || len(p.ModelLimits) != len(models) {
		return Invalid
	}
	for _, model := range models {
		n, ok := p.ModelLimits[model]
		if !ok || n < 0 || n > 10000 {
			return Invalid
		}
	}
	total := 0
	for _, lane := range []string{"memory", "reflection", "research"} {
		r, ok := p.Routes[lane]
		if !ok || r.Limit < 0 || r.Limit > p.Daily {
			return Invalid
		}
		if _, ok := p.ModelLimits[r.Model]; !ok {
			return Invalid
		}
		total += r.Limit
	}
	if total > p.Daily {
		return Invalid
	}
	return nil
}

type Ledger struct {
	db     *sql.DB
	now    func() time.Time
	models []string
	host   HostLimits
}

func Open(db *sql.DB, now func() time.Time) (*Ledger, error) {
	return OpenFor(db, now, []string{Economy, Research})
}

func OpenFor(db *sql.DB, now func() time.Time, models []string) (*Ledger, error) {
	return OpenLimited(db, now, models, HostLimits{})
}
func OpenLimited(db *sql.DB, now func() time.Time, models []string, host HostLimits) (*Ledger, error) {
	if !host.Valid() || !host.catalogOK(models) {
		return nil, Invalid
	}
	_, err := db.Exec(`
    CREATE TABLE IF NOT EXISTS policies(owner TEXT PRIMARY KEY REFERENCES devices(id),body TEXT NOT NULL);
    CREATE TABLE IF NOT EXISTS attempts(
        id TEXT PRIMARY KEY,owner TEXT NOT NULL REFERENCES devices(id),
        run TEXT NOT NULL,lane TEXT NOT NULL,model TEXT NOT NULL,created_ms INTEGER NOT NULL,
        duration_ms INTEGER NOT NULL,state TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS attempts_window ON attempts(owner,created_ms);
    CREATE INDEX IF NOT EXISTS attempts_run ON attempts(owner,run);
    UPDATE attempts SET state='unknown' WHERE state='reserved';` + costSchema + usdSchema + toolSchema)
	if err != nil {
		return nil, err
	}
	ledger := &Ledger{db, now, slices.Clone(models), host}
	if err = ledger.disableUnavailable(); err != nil {
		return nil, err
	}
	return ledger, nil
}

// Persist the disabled state. Returning an off preset only on read would
// leave the capture trigger active and revive old consents on the next boot.
func (l *Ledger) disableUnavailable() error {
	rows, err := l.db.Query("SELECT owner,body FROM policies")
	if err != nil {
		return err
	}
	defer rows.Close()
	resets := map[string]Policy{}
	for rows.Next() {
		var owner string
		var raw []byte
		var p Policy
		if err = rows.Scan(&owner, &raw); err != nil {
			return err
		}
		if err = json.Unmarshal(raw, &p); err != nil {
			return err
		}
		l.adaptCatalog(&p)
		if l.validate(p) != nil {
			off, e := l.Preset("off")
			if e != nil {
				off = Policy{}
			}
			off.Version = p.Version + 1
			resets[owner] = off
		}
	}
	if err = rows.Err(); err != nil {
		return err
	}
	if len(resets) == 0 {
		return nil
	}
	tx, err := l.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	for owner, p := range resets {
		raw, err := json.Marshal(p)
		if err != nil {
			return err
		}
		if _, err = tx.Exec("UPDATE policies SET body=? WHERE owner=?", string(raw), owner); err != nil {
			return err
		}
	}
	return tx.Commit()
}

type query interface{ QueryRow(string, ...any) *sql.Row }

func (l *Ledger) Models() []string { return slices.Clone(l.models) }
func (l *Ledger) Preset(name string) (Policy, error) {
	p, err := Preset(name)
	if err != nil || len(l.models) == 0 {
		return Policy{}, Invalid
	}
	p.ModelLimits = map[string]int{}
	for _, model := range l.models {
		p.ModelLimits[model] = p.Daily
	}
	for key, r := range p.Routes {
		r.Model = l.models[0]
		if key == "research" && len(l.models) > 1 && !PaidModel(l.models[1]) {
			r.Model = l.models[1]
		}
		p.Routes[key] = r
	}
	return p, nil
}

func (l *Ledger) adaptCatalog(p *Policy) {
	// Adding a host capability must not change the user's existing local routes.
	if p.ModelLimits != nil {
		for _, id := range []string{GPTNano, GPTMini, GeminiLite} {
			if slices.Contains(l.models, id) {
				if _, ok := p.ModelLimits[id]; !ok {
					p.ModelLimits[id] = p.Daily
				}
			} else {
				delete(p.ModelLimits, id)
			}
		}
	}
	if p.PriceID == "" && p.ModelLimits != nil {
		if l.host.Paid() {
			if _, ok := p.ModelLimits[Flash]; !ok {
				p.ModelLimits[Flash] = p.Daily
			}
		} else {
			delete(p.ModelLimits, Flash)
		}
	}
}
func (l *Ledger) policy(q query, owner string) (Policy, error) {
	var raw []byte
	err := q.QueryRow("SELECT body FROM policies WHERE owner=?", owner).Scan(&raw)
	if errors.Is(err, sql.ErrNoRows) {
		return l.Preset("off")
	}
	if err != nil {
		return Policy{}, err
	}
	var p Policy
	if err = json.Unmarshal(raw, &p); err != nil {
		return p, err
	}
	l.adaptCatalog(&p)
	// Never substitute another model into an enabled policy after a restart.
	if err := l.validate(p); err != nil {
		off, e := l.Preset("off")
		off.Version = p.Version
		return off, e
	}
	return p, nil
}
func (l *Ledger) Policy(owner string) (Policy, error) { return l.policy(l.db, owner) }
func (l *Ledger) Save(owner string, p Policy) (Policy, error) {
	if p.DreamAt == "" && !p.DreamEnabled {
		p.DreamAt = "02:00"
	}
	if err := l.validate(p); err != nil {
		return Policy{}, err
	}
	tx, err := l.db.Begin()
	if err != nil {
		return Policy{}, err
	}
	defer tx.Rollback()
	current, err := l.policy(tx, owner)
	if err != nil {
		return Policy{}, err
	}
	if p.Version != current.Version {
		return Policy{}, Conflict
	}
	p.Version++
	b, err := json.Marshal(p)
	if err != nil {
		return Policy{}, err
	}
	_, err = tx.Exec("INSERT INTO policies(owner,body) VALUES(?,?) ON CONFLICT(owner) DO UPDATE SET body=excluded.body", owner, string(b))
	if err != nil {
		return Policy{}, err
	}
	return p, tx.Commit()
}

type Usage struct {
	Spending
	Today      int       `json:"today"`
	Week       int       `json:"week"`
	Held       int       `json:"held_today"`
	Unknown    int       `json:"unknown_today"`
	Elapsed    int64     `json:"used_or_reserved_ms"`
	DayResets  time.Time `json:"day_resets"`
	WeekResets time.Time `json:"week_resets"`
}
type Request struct {
	Owner, Run, ID, Lane, Model string
	Version                     int
	Library                     bool
}
type counts struct {
	Usage
	lane, model, run int
	runMs            int64
}

func read(q query, r Request, at time.Time) (counts, error) {
	// Fixed Asia/Shanghai billing boundaries; device clock and timezone are ignored.
	day, _ := windows(at)
	week := day.AddDate(0, 0, -(int(day.Weekday())+6)%7)
	var c counts
	c.DayResets = day.AddDate(0, 0, 1)
	c.WeekResets = week.AddDate(0, 0, 7)
	err := q.QueryRow(`SELECT COUNT(*),count(*) FILTER(WHERE created_ms>=?1),
        count(*) FILTER(WHERE created_ms>=?1 AND lane=?2),
        count(*) FILTER(WHERE created_ms>=?1 AND model=?3),
        count(*) FILTER(WHERE created_ms>=?1 AND state='reserved'),
        count(*) FILTER(WHERE created_ms>=?1 AND state='unknown'),
        COALESCE(SUM(duration_ms) FILTER(WHERE created_ms>=?1),0)
        FROM attempts WHERE owner=?4 AND created_ms>=?5`, day.UnixMilli(), r.Lane, r.Model, r.Owner, week.UnixMilli()).
		Scan(&c.Week, &c.Today, &c.lane, &c.model, &c.Held, &c.Unknown, &c.Elapsed)
	if err == nil && r.Run != "" {
		err = q.QueryRow("SELECT count(*),COALESCE(SUM(duration_ms),0) FROM attempts WHERE owner=? AND run=?", r.Owner, r.Run).Scan(&c.run, &c.runMs)
	}
	return c, err
}

func (l *Ledger) Usage(owner string) (Usage, error) {
	tx, err := l.db.Begin()
	if err != nil {
		return Usage{}, err
	}
	defer tx.Rollback()
	now := l.now()
	c, err := read(tx, Request{Owner: owner}, now)
	if err == nil {
		c.Spending, err = spending(tx, owner, now)
	}
	return c.Usage, err
}

type Limit string

func (l Limit) Error() string { return string(l) }

// WaitForQuota is true only for pre-dispatch denials. Never replay a
// timeout, missing receipt, invalid price, or private-input rejection.
func (l Limit) WaitForQuota() bool {
	switch l {
	case "daily", "weekly", "model", "category", "library_daily", "per_run",
		"host_daily", "host_monthly", "cost_daily", "cost_monthly",
		"usd_host_daily", "usd_host_monthly", "usd_cost_daily", "usd_cost_monthly",
		"web_daily", "codex_daily", "host_web_daily", "host_codex_daily":
		return true
	}
	return false
}

// Reserve serializes the last-slot decision with insertion. A restart never
// silently refunds an attempt whose outcome is unknown.
func (l *Ledger) Reserve(r Request) (time.Duration, error) {
	tx, err := l.db.Begin()
	if err != nil {
		return 0, err
	}
	defer tx.Rollback()
	p, err := l.policy(tx, r.Owner)
	if err != nil {
		return 0, err
	}
	if !p.Enabled || p.Paused {
		return 0, Limit("disabled")
	}
	route, ok := p.Routes[r.Lane]
	tool := external(r.Model)
	// A research step invokes exactly one destination. A web or Codex
	// operation consumes the research lane and its own tool quota, without
	// inventing a background model call or charge.
	if !ok || r.Version != p.Version || tool == "" && route.Model != r.Model ||
		tool != "" && (r.Lane != "research" || r.Library || r.Model != p.Target(tool)) {
		return 0, Conflict
	}
	now := l.now()
	c, err := read(tx, r, now)
	if err != nil {
		return 0, err
	}
	switch {
	case c.Today >= p.Daily:
		return 0, Limit("daily")
	case c.Week >= p.Weekly:
		return 0, Limit("weekly")
	case c.lane >= route.Limit:
		return 0, Limit("category")
	case tool == "" && c.model >= p.ModelLimits[r.Model]:
		return 0, Limit("model")
	case c.run >= p.PerRun:
		return 0, Limit("per_run")
	}
	remaining := min(int64(p.DailySeconds)*1000-c.Elapsed, int64(p.RunSeconds)*1000-c.runMs, c.DayResets.Sub(now).Milliseconds())
	if remaining <= 0 {
		return 0, Limit("time")
	}
	result, err := tx.Exec(`INSERT INTO attempts(id,owner,run,lane,model,created_ms,duration_ms,state)
        VALUES(?,?,?,?,?,?,?,'reserved') ON CONFLICT(id) DO NOTHING`, r.ID, r.Owner, r.Run, r.Lane, r.Model, now.UnixMilli(), remaining)
	if err != nil {
		return 0, err
	}
	n, err := result.RowsAffected()
	if err != nil {
		return 0, err
	}
	if n != 1 {
		return 0, Conflict
	}
	if err = l.reserveExtras(tx, r, p, now); err != nil {
		return 0, err
	}
	return time.Duration(remaining) * time.Millisecond, tx.Commit()
}
func (l *Ledger) Settle(r Request, duration time.Duration) error {
	if PaidModel(r.Model) {
		return Invalid
	}
	elapsed := max(int64(1), duration.Milliseconds())
	_, err := l.db.Exec("UPDATE attempts SET state='settled',duration_ms=? WHERE owner=? AND id=? AND model=? AND run=? AND state IN ('reserved','unknown')", elapsed, r.Owner, r.ID, r.Model, r.Run)
	return err
}
