package scheduler

import (
	"database/sql"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"phoneassistant/internal/budget"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/memory"
)

func suggestion(s memory.Source) string {
	content := strings.TrimSpace(s.Text)
	if utf8.RuneCountInString(content) > 200 || strings.ContainsAny(content, "\r\n") || memory.Sensitive(content) {
		return ""
	}
	for _, stop := range []string{"不想", "不用", "别再", "不要", "取消", "忘记", "暂停", "密码", "验证码", "身份证", "银行卡"} {
		if strings.Contains(content, stop) {
			return ""
		}
	}
	for _, prefix := range []string{"以后想弄清", "我想弄清", "我想研究", "我想了解", "我想知道", "我准备", "我打算", "帮我调研", "帮我研究", "研究一下", "待研究", "调研一下"} {
		if text, found := strings.CutPrefix(content, prefix); found && utf8.RuneCountInString(strings.TrimSpace(text)) >= 2 {
			return content
		}
	}
	if s.Category == "research" && strings.HasSuffix(content, "？") && utf8.RuneCountInString(content) >= 5 {
		return content
	}
	return ""
}

type Advance struct {
	Request  string `json:"request_id"`
	Category string `json:"category"`
	Version  int    `json:"version"`
}

// A manual run uses the same queue, reservation, capture filter and draft
// publication as the nightly worker. One button press can select one batch.
func (d *Scheduler) Advance(owner string, input Advance) (Result, error) {
	d.mu.Lock()
	defer d.mu.Unlock()
	var zero Result
	if !validID.MatchString(input.Request) || len(input.Request) > 75 || instructions[input.Category] == "" {
		return zero, budget.Invalid
	}
	job := Job{RequestID: "dream-manual-" + input.Request, Category: input.Category, Version: input.Version}
	old, err := load(d.db.QueryRow("SELECT body,state FROM demo_jobs WHERE owner=? AND request=?", owner, job.RequestID))
	if err == nil {
		if old.Job != job {
			return zero, budget.Conflict
		}
		return old, nil
	}
	if !errors.Is(err, sql.ErrNoRows) {
		return zero, err
	}
	if _, busy := d.running[owner]; busy || d.stopped {
		return zero, harness.ErrBusy
	}
	p, err := d.Ledger.Policy(owner)
	if err != nil {
		return zero, err
	}
	if p.Version != input.Version {
		return zero, budget.Conflict
	}
	route := p.Routes[input.Category]
	if !p.Enabled || p.Paused || !p.DreamEnabled || route.Limit <= 0 || p.ModelLimits[route.Model] <= 0 {
		return zero, &harness.Fault{Code: 409, Message: "请开启 Dreaming 并为该类别及其模型分配额度。"}
	}
	items, err := d.Memory.Batch(owner, input.Category, p.CollectChats)
	if err != nil {
		return zero, err
	}
	if len(items) == 0 {
		return zero, &harness.Fault{Code: 409, Message: "该类别目前没有可整理的资料。"}
	}
	return d.startBatchLocked(owner, job, p, items)
}

type Day struct {
	Date       string `json:"date"`
	Total      int    `json:"total"`
	Memory     int    `json:"memory"`
	Reflection int    `json:"reflection"`
	Research   int    `json:"research"`
	Web        int    `json:"web"`
	Codex      int    `json:"codex"`
	Library    int    `json:"library"`
	Unknown    int    `json:"unknown"`
	Reserved   int    `json:"reserved"`
	USDMicro   int64  `json:"usd_micro"`
	Micro      int64  `json:"amount_micro"`
	Elapsed    int64  `json:"elapsed_ms"`
}

type SummaryRun struct {
	ID        string `json:"id"`
	Category  string `json:"category"`
	Model     string `json:"model"`
	Status    string `json:"status"`
	Reason    string `json:"reason,omitempty"`
	Manual    bool   `json:"manual"`
	Started   int64  `json:"started_ms"`
	Ended     int64  `json:"ended_ms"`
	Count     int    `json:"source_count"`
	Draft     string `json:"memory_id,omitempty"`
	State     string `json:"memory_state,omitempty"`
	Suggested int    `json:"suggestions"`
	Growth    int    `json:"changes"`
}
type Report struct {
	Days      []Day          `json:"days"`
	Runs      []SummaryRun   `json:"runs"`
	Queue     map[string]int `json:"queue"`
	Held      int            `json:"held"`
	Proposed  int            `json:"proposed"`
	Pending   int            `json:"pending"`
	Changes   int            `json:"changes"`
	Generated int64          `json:"generated_ms"`
}

// Reports are projections of live records. Deleting a source removes the
// link and suggestion count. Usage remains auditable without a second copy
// of a question, summary, chat or sensitive input in a reporting table.
func (d *Scheduler) Report(owner string) (Report, error) {
	at := d.now().In(zone)
	morning := time.Date(at.Year(), at.Month(), at.Day(), 0, 0, 0, 0, zone)
	report := Report{Days: make([]Day, 7), Runs: []SummaryRun{}, Queue: map[string]int{"memory": 0, "reflection": 0, "research": 0}, Generated: at.UnixMilli()}
	for i := range report.Days {
		report.Days[i].Date = morning.AddDate(0, 0, -i).Format("2006-01-02")
	}
	tx, err := d.db.Begin()
	if err != nil {
		return Report{}, err
	}
	defer tx.Rollback()
	err = tx.QueryRow(`SELECT
        (SELECT count(*) FROM dream_sources WHERE owner=?1 AND state='held'),
        (SELECT count(*) FROM goals WHERE owner=?1 AND state='proposed' AND expires>?2),
        (SELECT count(*) FROM memories WHERE owner=?1 AND state='pending'),
        (SELECT count(*) FROM persona_events WHERE owner=?1 AND state='pending')`, owner, at.UnixMilli()).
		Scan(&report.Held, &report.Proposed, &report.Pending, &report.Changes)
	if err != nil {
		return Report{}, err
	}
	for lane := range report.Queue {
		var count int
		err = tx.QueryRow("SELECT count(*) FROM dream_sources WHERE owner=? AND category=? AND state='queued'", owner, lane).Scan(&count)
		if err != nil {
			return Report{}, err
		}
		report.Queue[lane] = count
	}
	rows, err := tx.Query(`SELECT date(a.created_ms/1000,'unixepoch','+8 hours'),count(*),
        count(*) FILTER(WHERE lane='memory'),count(*) FILTER(WHERE lane='reflection'),
        count(*) FILTER(WHERE lane='research'),count(*) FILTER(WHERE r.tool='web'),count(*) FILTER(WHERE r.tool='codex'),
        count(l.attempt),count(*) FILTER(WHERE a.state='unknown'),count(*) FILTER(WHERE a.state='reserved'),
        coalesce(sum(c.amount),0),coalesce(sum(u.amount),0),coalesce(sum(a.duration_ms),0)
        FROM attempts a LEFT JOIN research_calls r ON r.attempt=a.id AND r.owner=a.owner
        LEFT JOIN usd_costs u ON u.attempt=a.id AND u.owner=a.owner
        LEFT JOIN costs c ON c.attempt=a.id AND c.owner=a.owner
        LEFT JOIN library_calls l ON l.attempt=a.id AND l.owner=a.owner
        WHERE a.owner=? AND a.created_ms>=? AND a.created_ms<? GROUP BY 1`,
		owner, morning.AddDate(0, 0, -6).UnixMilli(), morning.AddDate(0, 0, 1).UnixMilli())
	if err != nil {
		return Report{}, err
	}
	defer rows.Close()
	for rows.Next() {
		var day Day
		if err = rows.Scan(&day.Date, &day.Total, &day.Memory, &day.Reflection, &day.Research, &day.Web, &day.Codex, &day.Library, &day.Unknown, &day.Reserved, &day.Micro, &day.USDMicro, &day.Elapsed); err != nil {
			return Report{}, err
		}
		for i, ref := range report.Days {
			if day.Date == ref.Date {
				report.Days[i] = day
				break
			}
		}
	}
	if err = rows.Err(); err != nil {
		return Report{}, err
	}
	rows.Close()
	rows, err = tx.Query(`SELECT j.id,json_extract(j.body,'$.category'),json_extract(j.body,'$.model'),j.state,
        coalesce(json_extract(j.body,'$.reason'),''),j.request GLOB 'dream-manual-*',
        coalesce(json_extract(j.body,'$.started_ms'),0),coalesce(json_extract(j.body,'$.ended_ms'),0),
        coalesce(json_extract(j.body,'$.source_count'),0),coalesce(m.id,''),coalesce(m.state,''),
        (SELECT count(*) FROM dream_sources src JOIN goals g ON g.owner=src.owner AND g.source=src.id WHERE src.owner=j.owner AND src.run=j.id AND g.state='proposed'),
        (SELECT count(*) FROM persona_events pe WHERE pe.owner=j.owner AND pe.run=j.id AND pe.state='pending')
        FROM demo_jobs j LEFT JOIN memories m ON m.owner=j.owner AND m.run=j.id
        WHERE j.owner=? AND j.request GLOB 'dream-*' AND json_extract(j.body,'$.scheduled')=1
        ORDER BY j.rowid DESC LIMIT 30`, owner)
	if err != nil {
		return Report{}, err
	}
	defer rows.Close()
	for rows.Next() {
		var w SummaryRun
		err = rows.Scan(&w.ID, &w.Category, &w.Model, &w.Status, &w.Reason, &w.Manual, &w.Started, &w.Ended, &w.Count, &w.Draft, &w.State, &w.Suggested, &w.Growth)
		if err != nil {
			return Report{}, err
		}
		report.Runs = append(report.Runs, w)
	}
	return report, rows.Err()
}
