package budget

import (
	"database/sql"
	"errors"
	"time"
)

// CNY, peak rates without a cache discount. Amounts in the ledger are integer
// millionths of one yuan. Do not estimate a token upper bound from characters.
// https://api-docs.deepseek.com/zh-cn/quick_start/pricing
const (
	Flash              = "deepseek/deepseek-flash"
	PriceID            = "flash-cny-20261218-v1"
	maxInput     int64 = 1 << 20
	maxOutput    int64 = 1024
	inputRate    int64 = 2
	outputRate   int64 = 8
	reserveMicro       = maxInput*inputRate + maxOutput*outputRate
	microPerFen        = 10_000
	MaxFen             = 100_000_000
)

var shanghai = time.FixedZone("UTC+8", 8*3600)
var validFrom = time.Date(2026, 12, 18, 0, 0, 0, 0, shanghai)
var validUntil = time.Date(2027, 1, 18, 0, 0, 0, 0, shanghai)

type HostLimits struct {
	ToolCaps
	DailyFen   int64 `json:"daily_fen"`
	MonthlyFen int64 `json:"monthly_fen"`
	Library    bool  `json:"library"`
}

func (h HostLimits) Paid() bool { return h.DailyFen > 0 && h.MonthlyFen > 0 }
func enough(daily, monthly int64) bool {
	return daily > 0 && monthly > 0 && daily <= MaxFen && monthly <= MaxFen &&
		daily*microPerFen >= reserveMicro && monthly*microPerFen >= reserveMicro
}
func (h HostLimits) Valid() bool {
	return h.ToolCaps.valid() && (h.DailyFen == 0 && h.MonthlyFen == 0 || enough(h.DailyFen, h.MonthlyFen))
}

type Price struct {
	ID               string    `json:"id"`
	Model            string    `json:"model"`
	Currency         string    `json:"currency"`
	ValidUntil       time.Time `json:"valid_until"`
	Active           bool      `json:"active"`
	ReserveMicro     int64     `json:"reserve_micro"`
	InputPerMillion  int64     `json:"input_per_million"`
	OutputPerMillion int64     `json:"output_per_million"`
}

func current(at time.Time) bool { return !at.Before(validFrom) && at.Before(validUntil) }
func (l *Ledger) Price() *Price {
	if !l.host.Paid() {
		return nil
	}
	return &Price{PriceID, Flash, "CNY", validUntil, current(l.now()), reserveMicro, inputRate, outputRate}
}
func (l *Ledger) Host() HostLimits { return l.host }

func (l *Ledger) validate(p Policy) error {
	if err := p.validateFor(l.models); err != nil {
		return err
	}
	if !p.ToolCaps.within(l.host.ToolCaps) {
		return Invalid
	}
	if p.LibraryDaily < 0 || p.LibraryDaily > 1000 || p.LibraryDaily > 0 && (!l.host.Library || p.Routes["research"].Model == Flash) {
		return Invalid
	}
	if p.CloudChats != (p.CollectChats && p.Routes["memory"].Model == Flash) {
		return Invalid
	}
	if p.PriceID == "" {
		if p.DailyFen != 0 || p.MonthlyFen != 0 {
			return Invalid
		}
		for _, r := range p.Routes {
			if r.Model == Flash {
				return Invalid
			}
		}
		return nil
	}
	if p.PriceID != PriceID || !l.host.Paid() || !enough(p.DailyFen, p.MonthlyFen) ||
		p.DailyFen > l.host.DailyFen || p.MonthlyFen > l.host.MonthlyFen {
		return Invalid
	}
	return nil
}

const costSchema = `
    CREATE TABLE IF NOT EXISTS costs(
        attempt TEXT PRIMARY KEY REFERENCES attempts(id) ON DELETE CASCADE,
        owner TEXT NOT NULL REFERENCES devices(id), created_ms INTEGER NOT NULL,
        price_id TEXT NOT NULL, amount INTEGER NOT NULL, input INTEGER, output INTEGER
    );
    CREATE INDEX IF NOT EXISTS costs_period ON costs(created_ms,owner,amount);
    CREATE INDEX IF NOT EXISTS costs_owner ON costs(owner,created_ms);
    CREATE TABLE IF NOT EXISTS library_calls(
        attempt TEXT PRIMARY KEY REFERENCES attempts(id) ON DELETE CASCADE,
        owner TEXT NOT NULL REFERENCES devices(id), created_ms INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS library_window ON library_calls(owner,created_ms);`

type Spending struct {
	TodayMicro   int64     `json:"today_micro"`
	MonthMicro   int64     `json:"month_micro"`
	HeldMicro    int64     `json:"held_micro"`
	UnknownMicro int64     `json:"unknown_micro"`
	MonthInput   int64     `json:"month_input"`
	MonthOutput  int64     `json:"month_output"`
	MonthResets  time.Time `json:"month_resets"`
	LibraryToday int       `json:"library_today"`
	WebToday     int       `json:"web_today"`
	CodexToday   int       `json:"codex_today"`
}

func windows(at time.Time) (time.Time, time.Time) {
	at = at.In(shanghai)
	day := time.Date(at.Year(), at.Month(), at.Day(), 0, 0, 0, 0, shanghai)
	return day, day.AddDate(0, 0, 1-at.Day())
}

// Use a separate period query from request quotas to avoid double-counting
// rows at a week/month boundary. No other device's spending is returned.
func spending(q query, owner string, at time.Time) (Spending, error) {
	day, month := windows(at)
	s := Spending{MonthResets: month.AddDate(0, 1, 0)}
	err := q.QueryRow(`SELECT coalesce(sum(c.amount) FILTER(WHERE c.created_ms>=?1),0),
        coalesce(sum(c.amount),0),
        coalesce(sum(c.amount) FILTER(WHERE a.state='reserved'),0),
        coalesce(sum(c.amount) FILTER(WHERE a.state='unknown'),0),
        coalesce(sum(c.input),0),coalesce(sum(c.output),0),
        (SELECT count(*) FROM library_calls WHERE owner=?2 AND created_ms>=?1),
        (SELECT count(*) FROM research_calls WHERE owner=?2 AND created_ms>=?1 AND tool='web'),
        (SELECT count(*) FROM research_calls WHERE owner=?2 AND created_ms>=?1 AND tool='codex')
        FROM costs c JOIN attempts a ON a.id=c.attempt WHERE c.owner=?2 AND c.created_ms>=?3`,
		day.UnixMilli(), owner, month.UnixMilli()).Scan(&s.TodayMicro, &s.MonthMicro, &s.HeldMicro, &s.UnknownMicro, &s.MonthInput, &s.MonthOutput, &s.LibraryToday, &s.WebToday, &s.CodexToday)
	return s, err
}

func (l *Ledger) reserveExtras(tx *sql.Tx, r Request, p Policy, now time.Time) error {
	day, month := windows(now)
	ms := now.UnixMilli()
	if tool := external(r.Model); tool != "" {
		return l.reserveTool(tx, r, p, now, tool)
	}
	if r.Library {
		if r.Lane != "research" || !l.host.Library || p.LibraryDaily <= 0 || r.Model == Flash {
			return Invalid
		}
		var count int
		if err := tx.QueryRow("SELECT count(*) FROM library_calls WHERE owner=? AND created_ms>=?", r.Owner, day.UnixMilli()).Scan(&count); err != nil {
			return err
		}
		if count >= p.LibraryDaily {
			return Limit("library_daily")
		}
		if _, err := tx.Exec("INSERT INTO library_calls VALUES(?,?,?)", r.ID, r.Owner, ms); err != nil {
			return err
		}
	}
	if r.Model != Flash {
		return nil
	}
	if !current(now) || p.PriceID != PriceID || !l.host.Paid() {
		return Limit("price_expired")
	}
	var today, monthly, allToday, allMonthly int64
	err := tx.QueryRow(`SELECT coalesce(sum(amount) FILTER(WHERE owner=?1 AND created_ms>=?2),0),
        coalesce(sum(amount) FILTER(WHERE owner=?1),0),coalesce(sum(amount) FILTER(WHERE created_ms>=?2),0),
        coalesce(sum(amount),0) FROM costs WHERE created_ms>=?3`, r.Owner, day.UnixMilli(), month.UnixMilli()).Scan(&today, &monthly, &allToday, &allMonthly)
	if err != nil {
		return err
	}
	switch {
	case today+reserveMicro > p.DailyFen*microPerFen:
		return Limit("cost_daily")
	case monthly+reserveMicro > p.MonthlyFen*microPerFen:
		return Limit("cost_monthly")
	case allToday+reserveMicro > l.host.DailyFen*microPerFen:
		return Limit("host_daily")
	case allMonthly+reserveMicro > l.host.MonthlyFen*microPerFen:
		return Limit("host_monthly")
	}
	_, err = tx.Exec("INSERT INTO costs(attempt,owner,created_ms,price_id,amount) VALUES(?,?,?,?,?)", r.ID, r.Owner, ms, PriceID, reserveMicro)
	return err
}

// Check remains necessary after reserving: the user can revoke a device or
// pause a job while it waits on disk or on a tool.
func (l *Ledger) Check(r Request) error {
	var ok bool
	err := l.db.QueryRow(`SELECT EXISTS(SELECT 1 FROM attempts a JOIN devices d ON d.id=a.owner
        JOIN policies p ON p.owner=a.owner WHERE a.owner=? AND a.run=? AND a.model=? AND a.state='reserved'
        AND d.revoked=0 AND json_extract(p.body,'$.version')=? AND (?='' OR a.id=?)
        AND a.created_ms>=?)`, r.Owner, r.Run, r.Model, r.Version, r.ID, r.ID, startOfDay(l.now())).Scan(&ok)
	if err != nil {
		return err
	}
	if !ok {
		return Conflict
	}
	if r.Model == Flash && !current(l.now()) {
		return Limit("price_expired")
	}
	return nil
}
func startOfDay(at time.Time) int64 { day, _ := windows(at); return day.UnixMilli() }

// Release only when the scheduler proved no provider or tool was entered.
func (l *Ledger) Release(r Request) error {
	_, err := l.db.Exec("DELETE FROM attempts WHERE id=? AND owner=? AND model=? AND run=? AND state='reserved'", r.ID, r.Owner, r.Model, r.Run)
	return err
}

// SettlePaid never credits an uncertain response. It allows a later verified
// receipt for an unknown attempt, and an identical receipt bills only once.
func (l *Ledger) SettlePaid(r Request, duration time.Duration, input, output int64) error {
	if r.Model != Flash {
		return Invalid
	}
	tx, err := l.db.Begin()
	if err != nil {
		return err
	}
	defer tx.Rollback()
	var state string
	var in, out sql.NullInt64
	err = tx.QueryRow(`SELECT a.state,c.input,c.output FROM attempts a JOIN costs c ON c.attempt=a.id
      WHERE a.id=? AND a.owner=? AND a.run=? AND a.model=? AND c.price_id=?`, r.ID, r.Owner, r.Run, r.Model, PriceID).Scan(&state, &in, &out)
	if errors.Is(err, sql.ErrNoRows) {
		return Conflict
	}
	if err != nil {
		return err
	}
	if state == "settled" {
		if in.Int64 != input || out.Int64 != output {
			return Conflict
		}
		return nil
	}
	known := input > 0 && input <= maxInput && output >= 0 && output <= maxOutput
	if known {
		state = "settled"
		_, err = tx.Exec("UPDATE costs SET amount=?,input=?,output=? WHERE attempt=?", input*inputRate+output*outputRate, input, output, r.ID)
		if err != nil {
			return err
		}
	} else {
		state = "unknown"
	}
	_, err = tx.Exec("UPDATE attempts SET duration_ms=?,state=? WHERE id=?", max(int64(1), duration.Milliseconds()), state, r.ID)
	if err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return err
	}
	if !known {
		return Limit("cost_unknown")
	}
	return nil
}
