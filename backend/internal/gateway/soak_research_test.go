//go:build evalperf

package gateway

import (
	"context"
	"encoding/json"
	"fmt"
	"time"

	"github.com/coder/websocket"
	"phoneassistant/internal/goals"
	"phoneassistant/internal/storage"
)

// Only socket zero opts in. The other two sockets must see exactly the old
// durable event stream. This also catches accidental fan-out to all sessions.
type soakResearch struct {
	store                            *goals.Store
	owner                            string
	goal                             goals.Goal
	pending                          bool
	starts, completions, withdrawals int
}

const researchWakeup = `{"event_seq":0,"type":"research.refresh","payload":{}}`

func (c *soakClient) watchResearch(ctx context.Context) {
	c.t.Helper()
	if err := c.sockets[0].Write(ctx, websocket.MessageText, []byte("research on")); err != nil {
		c.t.Fatal("subscription failed", err)
	}
	c.readWakeup(ctx)
	c.research.starts++
}

func (c *soakClient) readWakeup(ctx context.Context) {
	c.t.Helper()
	kind, data, err := c.sockets[0].Read(ctx)
	if err != nil || kind != websocket.MessageText || string(data) != researchWakeup {
		c.t.Fatal("missing or malformed research hint", len(data), err)
	}
}

// Commit a synthetic result while the model is still streaming. Do not
// wait for the WSS hint before sending a stop on that same connection.
func (c *soakClient) finishResearch(index int) {
	c.t.Helper()
	r := c.research
	if r.pending || r.starts == 0 {
		c.t.Fatal("invalid watcher state")
	}
	now := time.Now()
	request := fmt.Sprintf("study-%d", index)
	g, err := r.store.Create(r.owner, goals.Input{Request: request, Title: request, Days: 2,
		Method: goals.Web, Questions: []string{"synthetic-question"}}, now)
	if err != nil {
		c.t.Fatal("prepare research", err)
	}
	r.goal, err = r.store.Mutate(r.owner, g.ID, now, func(g *goals.Goal) error {
		if err := g.Begin(request, "", "synthetic", g.Version, 1, now); err != nil {
			return err
		}
		return g.Finish(request, "synthetic-answer",
			[]goals.Reference{{Title: "synthetic-source", URL: "https://example.org"}}, "", false, now)
	})
	if err != nil {
		c.t.Fatal("commit research", err)
	}
	r.pending = true
}

// The cancellation receipt can race the content-free hint. Only this one
// outstanding hint may bypass the normal sequential chat event checks.
func (c *soakClient) readDuringCompletion(ctx context.Context, dst *storage.Event) error {
	for {
		kind, data, err := c.sockets[0].Read(ctx)
		if err != nil {
			return err
		}
		if kind != websocket.MessageText {
			return fmt.Errorf("unexpected frame type")
		}
		if c.research.pending && string(data) == researchWakeup {
			c.research.pending = false
			continue
		}
		return json.Unmarshal(data, dst)
	}
}

func (c *soakClient) verifyResearch(ctx context.Context) {
	c.t.Helper()
	r := c.research
	if r.pending {
		c.readWakeup(ctx)
		r.pending = false
	}
	var notices []goals.ResultNotice
	c.request(ctx, "GET", "/v2/goals/results", nil, 200, &notices)
	if len(notices) != 1 || notices[0].ID != r.goal.ID || notices[0].Title != r.goal.Title ||
		notices[0].Step != 1 || notices[0].Finished != r.goal.Steps[0].Finished {
		c.t.Fatal("live hint did not resolve to the committed result")
	}
	r.completions++
	if err := r.store.Delete(r.owner, r.goal.ID, r.goal.Version); err != nil {
		c.t.Fatal("withdraw research", err)
	}
	c.request(ctx, "GET", "/v2/goals/results", nil, 200, &notices)
	if notices == nil || len(notices) != 0 {
		c.t.Fatal("withdrawn result still returned")
	}
	r.withdrawals++
}
