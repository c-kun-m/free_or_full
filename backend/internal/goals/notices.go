package goals

import (
	"context"
	"time"
)

// ResultNotice is a preview, never a tool request. Fetch the full goal by
// owner and id only when the person opens a card. No prompt, URL, answer,
// source material or attachment crosses the connection in the preview.
type ResultNotice struct {
	ID       string `json:"id"`
	Title    string `json:"title"`
	Priority int    `json:"priority"`
	Step     int    `json:"step"`
	Finished int64  `json:"finished_ms"`
	Expires  int64  `json:"expires_ms"`
}

// RecentResults only considers explicitly commissioned research. Unlike
// List, this path must still find a result behind a backlog of active plans.
func (s *Store) RecentResults(ctx context.Context, owner string, at time.Time) ([]ResultNotice, error) {
	now, since := at.UnixMilli(), at.Add(-7*24*time.Hour).UnixMilli()
	// Limit after filtering and ranking. A burst of completed checklists
	// must not hide an older, higher-priority research result.
	rows, err := s.db.QueryContext(ctx, `
      SELECT id,json_extract(body,'$.title'),priority,json_extract(body,'$.completed'),
        json_extract(body,'$.steps[#-1].finished_ms') AS completed_at,expires FROM goals
      WHERE owner=? AND source IS NULL AND state='done' AND updated>=? AND expires>?
        AND json_extract(body,'$.method') IN ('outline','library','web','codex')
        AND json_extract(body,'$.steps[#-1].state')='done'
        AND json_extract(body,'$.completed')=json_array_length(body,'$.steps')
        AND length(trim(json_extract(body,'$.steps[#-1].result')))>0
        AND completed_at BETWEEN ? AND ?
      ORDER BY priority DESC,completed_at DESC,id LIMIT 24`, owner, since, now, since, now)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := make([]ResultNotice, 0)
	for rows.Next() {
		var notice ResultNotice
		if err = rows.Scan(&notice.ID, &notice.Title, &notice.Priority, &notice.Step, &notice.Finished, &notice.Expires); err != nil {
			return nil, err
		}
		out = append(out, notice)
	}
	return out, rows.Err()
}
