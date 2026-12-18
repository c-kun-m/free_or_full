package gateway

import (
	"context"
	"net/http"
	"sync"

	"phoneassistant/internal/harness"
)

const revokeRoute = "POST /v2/device/revoke"

// Short requests are serialized against revocation for this device only.
// Long-lived event channels are canceled separately so an idle WebSocket
// cannot starve the revoke request.
type deviceGuard struct {
	mu      sync.RWMutex
	ctx     context.Context
	stop    context.CancelFunc
	revoked bool
}

func (a *API) guard(owner string) *deviceGuard {
	if g, ok := a.devices.Load(owner); ok {
		return g.(*deviceGuard)
	}
	ctx, cancel := context.WithCancel(a.shutdown)
	g, loaded := a.devices.LoadOrStore(owner, &deviceGuard{ctx: ctx, stop: cancel})
	if loaded {
		cancel()
	}
	return g.(*deviceGuard)
}

func (a *API) revoke(w http.ResponseWriter, r *http.Request, owner string) error {
	var in struct {
		Confirm bool `json:"confirm"`
	}
	if !decode(r, &in) || !in.Confirm {
		return harness.ErrInvalid
	}
	if err := a.rt.Revoke(owner); err != nil {
		return err
	}
	g := a.guard(owner)
	g.revoked = true
	g.stop()
	if a.stopBackground != nil {
		a.stopBackground(owner)
	}
	send(w, 200, map[string]bool{"accepted": true})
	return nil
}
