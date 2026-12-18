package budget

import (
	"database/sql"
	"slices"
	"strings"
	"time"
)

// This is a closed price book for standard, text-only API inference.
// The /v2/models catalogue exposes integer cents per million tokens, never
// a user-supplied price. There is no currency conversion or free-tier credit.
// https://developers.openai.com/api/docs/models/gpt-5-nano
// https://developers.openai.com/api/docs/models/gpt-5.4-mini
// https://ai.google.dev/gemini-api/docs/pricing
const (
	GPTNano    = "openai/gpt-5-nano-2025-08-07"
	GPTMini    = "openai/gpt-5.4-mini-2026-03-17"
	GeminiLite = "gemini/gemini-3.1-flash-lite"
	USDPriceID = "text-usd-20261218-v1"
)

// A rate contains only compile-time constants. It handles CNY as well as
// USD so checks, rounding and settlement never use different formulae.
type rate struct {
	table, price                                     string
	inputLimit, outputLimit, inputCents, outputCents int64
}

func quote(model string) (rate, bool) {
	switch model {
	case Flash:
		return rate{"costs", PriceID, maxInput, maxOutput, inputRate * 100, outputRate * 100}, true
	case GPTNano:
		return rate{"usd_costs", USDPriceID, 400000, 1024, 5, 40}, true
	case GPTMini:
		return rate{"usd_costs", USDPriceID, 400000, 1024, 75, 450}, true
	case GeminiLite:
		// Reserve the whole output window, including reported thoughts,
		// even though we ask the API for a much smaller response.
		return rate{"usd_costs", USDPriceID, 1 << 20, 65536, 25, 150}, true
	default:
		return rate{}, false
	}
}
func PaidModel(model string) bool        { _, ok := quote(model); return ok }
func (q rate) micro(in, out int64) int64 { return (in*q.inputCents + out*q.outputCents + 99) / 100 }
func (q rate) reserve() int64            { return q.micro(q.inputLimit, q.outputLimit) }

type USDPrice struct {
	Model        string `json:"model"`
	InputCents   int64  `json:"input_cents_per_million"`
	OutputCents  int64  `json:"output_cents_per_million"`
	ReserveMicro int64  `json:"reserve_micro"`
}
type USDPriceSheet struct {
	ID         string     `json:"id"`
	Active     bool       `json:"active"`
	ValidUntil time.Time  `json:"valid_until"`
	Prices     []USDPrice `json:"prices"`
}

func (h HostLimits) USDModelIDs() []string {
	if h.USDModels == "" {
		return nil
	}
	return strings.Split(h.USDModels, ",")
}
func enoughUSD(daily, monthly, required int64) bool {
	return required > 0 && daily > 0 && monthly > 0 && daily <= MaxFen && monthly <= MaxFen &&
		daily*microPerFen >= required && monthly*microPerFen >= required
}
func (h HostLimits) USDValid() bool {
	models := h.USDModelIDs()
	if len(models) == 0 {
		return h.DailyCents == 0 && h.MonthlyCents == 0
	}
	var minimum int64
	for i, id := range models {
		q, ok := quote(id)
		if !ok || q.price != USDPriceID || slices.Contains(models[:i], id) {
			return false
		}
		minimum = max(minimum, q.reserve())
	}
	return enoughUSD(h.DailyCents, h.MonthlyCents, minimum)
}
func (h HostLimits) catalogOK(models []string) bool {
	if len(models) == 0 {
		return !h.Paid() && h.USDModels == ""
	}
	if PaidModel(models[0]) || slices.Contains(models, Flash) != h.Paid() {
		return false
	}
	for _, id := range []string{GPTNano, GPTMini, GeminiLite} {
		if slices.Contains(h.USDModelIDs(), id) != slices.Contains(models, id) {
			return false
		}
	}
	for i, id := range models {
		if id == "" || slices.Contains(models[:i], id) {
			return false
		}
		if (strings.HasPrefix(id, "openai/") || strings.HasPrefix(id, "gemini/") || strings.HasPrefix(id, "deepseek/")) && !PaidModel(id) {
			return false
		}
	}
	return true
}

func (l *Ledger) USD() *USDPriceSheet {
	models := l.host.USDModelIDs()
	if len(models) == 0 {
		return nil
	}
	s := &USDPriceSheet{ID: USDPriceID, Active: current(l.now()), ValidUntil: validUntil}
	for _, model := range models {
		q, _ := quote(model)
		s.Prices = append(s.Prices, USDPrice{model, q.inputCents, q.outputCents, q.reserve()})
	}
	return s
}

func (l *Ledger) validateUSD(p Policy) error {
	var required int64
	for _, r := range p.Routes {
		if q, ok := quote(r.Model); ok && q.price == USDPriceID {
			required = max(required, q.reserve())
		}
	}
	if required == 0 {
		if p.USDPriceID != "" || p.DailyCents != 0 || p.MonthlyCents != 0 {
			return Invalid
		}
		return nil
	}
	if p.USDPriceID != USDPriceID || !enoughUSD(p.DailyCents, p.MonthlyCents, required) ||
		p.DailyCents > l.host.DailyCents || p.MonthlyCents > l.host.MonthlyCents {
		return Invalid
	}
	return nil
}

const usdSchema = `
    CREATE TABLE IF NOT EXISTS usd_costs(
        attempt TEXT PRIMARY KEY REFERENCES attempts(id) ON DELETE CASCADE,
        owner TEXT NOT NULL REFERENCES devices(id), created_ms INTEGER NOT NULL,
        price_id TEXT NOT NULL, amount INTEGER NOT NULL, input INTEGER, output INTEGER
    );
    CREATE INDEX IF NOT EXISTS usd_period ON usd_costs(created_ms,owner,amount);
    CREATE INDEX IF NOT EXISTS usd_owner ON usd_costs(owner,created_ms);`

type DollarSpending struct {
	USDToday   int64 `json:"usd_today_micro"`
	USDMonth   int64 `json:"usd_month_micro"`
	USDHeld    int64 `json:"usd_held_micro"`
	USDUnknown int64 `json:"usd_unknown_micro"`
	USDInput   int64 `json:"usd_month_input"`
	USDOutput  int64 `json:"usd_month_output"`
}

func (s *Spending) dollars(q query, owner string, day, month time.Time) error {
	return q.QueryRow(`SELECT coalesce(sum(c.amount) FILTER(WHERE c.created_ms>=?1),0),
        coalesce(sum(c.amount),0),
        coalesce(sum(c.amount) FILTER(WHERE a.state='reserved'),0),
        coalesce(sum(c.amount) FILTER(WHERE a.state='unknown'),0),
        coalesce(sum(c.input),0),coalesce(sum(c.output),0)
        FROM usd_costs c JOIN attempts a ON a.id=c.attempt WHERE c.owner=?2 AND c.created_ms>=?3`,
		day.UnixMilli(), owner, month.UnixMilli()).Scan(&s.USDToday, &s.USDMonth, &s.USDHeld, &s.USDUnknown, &s.USDInput, &s.USDOutput)
}

// Only a table identifier from quote is interpolated here. Other values
// remain bound parameters. The same transaction owns request and cost limits.
func (q rate) hold(tx *sql.Tx, r Request, p Policy, h HostLimits, now time.Time) error {
	day, month := windows(now)
	id, daily, monthly, hostDaily, hostMonthly := p.PriceID, p.DailyFen, p.MonthlyFen, h.DailyFen, h.MonthlyFen
	prefix := ""
	if q.price == USDPriceID {
		id, daily, monthly, hostDaily, hostMonthly = p.USDPriceID, p.DailyCents, p.MonthlyCents, h.DailyCents, h.MonthlyCents
		prefix = "usd_"
	}
	if !current(now) || id != q.price || hostDaily == 0 || hostMonthly == 0 {
		return Limit("price_expired")
	}
	var today, monthTotal, allToday, allMonthly int64
	err := tx.QueryRow(`SELECT coalesce(sum(amount) FILTER(WHERE owner=?1 AND created_ms>=?2),0),
        coalesce(sum(amount) FILTER(WHERE owner=?1),0),coalesce(sum(amount) FILTER(WHERE created_ms>=?2),0),
        coalesce(sum(amount),0) FROM `+q.table+` WHERE created_ms>=?3`, r.Owner, day.UnixMilli(), month.UnixMilli()).Scan(&today, &monthTotal, &allToday, &allMonthly)
	if err != nil {
		return err
	}
	amount := q.reserve()
	switch {
	case today+amount > daily*microPerFen:
		return Limit(prefix + "cost_daily")
	case monthTotal+amount > monthly*microPerFen:
		return Limit(prefix + "cost_monthly")
	case allToday+amount > hostDaily*microPerFen:
		return Limit(prefix + "host_daily")
	case allMonthly+amount > hostMonthly*microPerFen:
		return Limit(prefix + "host_monthly")
	}
	_, err = tx.Exec("INSERT INTO "+q.table+"(attempt,owner,created_ms,price_id,amount) VALUES(?,?,?,?,?)", r.ID, r.Owner, now.UnixMilli(), q.price, amount)
	return err
}
