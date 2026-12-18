package budget

import (
	"database/sql"
	"regexp"
	"strings"
	"time"
)

// ToolCaps binds a quota to one named destination. Both the computer and
// the paired owner must opt in. A changed destination invalidates consent.
type ToolCaps struct {
	WebProvider string `json:"web_provider,omitempty"`
	WebDaily    int    `json:"web_daily,omitempty"`
	CodexModel  string `json:"codex_model,omitempty"`
	CodexDaily  int    `json:"codex_daily,omitempty"`
}

var codexModel = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,79}$`)
var searxProvider = regexp.MustCompile(`^searxng:([a-z0-9][a-z0-9-]{0,62}\.)+[a-z]{2,24}$`)

func (t ToolCaps) valid() bool {
	web := t.WebProvider == "" && t.WebDaily == 0 ||
		t.WebDaily >= 1 && t.WebDaily <= 1000 &&
			(t.WebProvider == "wikipedia-zh" || t.WebProvider == "wikipedia-en" ||
				len(t.WebProvider) <= 220 && searxProvider.MatchString(t.WebProvider))
	codex := t.CodexModel == "" && t.CodexDaily == 0 ||
		t.CodexDaily >= 1 && t.CodexDaily <= 100 && codexModel.MatchString(t.CodexModel)
	return web && codex
}

func (t ToolCaps) within(host ToolCaps) bool {
	return t.valid() && (t.WebDaily == 0 || t.WebProvider == host.WebProvider && t.WebDaily <= host.WebDaily) &&
		(t.CodexDaily == 0 || t.CodexModel == host.CodexModel && t.CodexDaily <= host.CodexDaily)
}

func (t ToolCaps) Target(tool string) string {
	switch tool {
	case "web":
		if t.WebDaily > 0 {
			return "web/" + t.WebProvider
		}
	case "codex":
		if t.CodexDaily > 0 {
			return "codex/" + t.CodexModel
		}
	}
	return ""
}

func external(model string) string {
	switch {
	case strings.HasPrefix(model, "web/"):
		return "web"
	case strings.HasPrefix(model, "codex/"):
		return "codex"
	}
	return ""
}

const toolSchema = `
CREATE TABLE IF NOT EXISTS research_calls(
    attempt TEXT PRIMARY KEY REFERENCES attempts(id) ON DELETE CASCADE,
    owner TEXT NOT NULL REFERENCES devices(id),tool TEXT NOT NULL,created_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS tool_period ON research_calls(tool,created_ms,owner);
CREATE INDEX IF NOT EXISTS tool_usage ON research_calls(owner,created_ms,tool);`

func (l *Ledger) reserveTool(tx *sql.Tx, r Request, p Policy, at time.Time, tool string) error {
	if r.Library || r.Lane != "research" || r.Model != p.Target(tool) {
		return Invalid
	}
	personal, shared := p.WebDaily, l.host.WebDaily
	if tool == "codex" {
		personal, shared = p.CodexDaily, l.host.CodexDaily
	}
	var owner, total int
	err := tx.QueryRow(`SELECT count(*) FILTER(WHERE owner=?),count(*) FROM research_calls
                     WHERE tool=? AND created_ms>=?`, r.Owner, tool, startOfDay(at)).Scan(&owner, &total)
	if err != nil {
		return err
	}
	if owner >= personal {
		return Limit(tool + "_daily")
	}
	if total >= shared {
		return Limit("host_" + tool + "_daily")
	}
	_, err = tx.Exec("INSERT INTO research_calls VALUES(?,?,?,?)", r.ID, r.Owner, tool, at.UnixMilli())
	return err
}
