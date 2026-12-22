package gateway

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"database/sql"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"log"
	"net"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode/utf8"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
	"phoneassistant/internal/harness"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/storage"
)

type API struct {
	devices        sync.Map
	stopBackground func(string)
	libraryIndex   bool
	watchResults   func(string) (<-chan struct{}, func())
	db             *storage.Store
	rt             *harness.Runtime
	mux            *http.ServeMux
	shutdown       context.Context
	pairing        sync.Mutex
	code           [32]byte
	expires        time.Time
	limits         sync.Mutex
	counts         map[string]int
	reset          time.Time
}

type endpoint func(http.ResponseWriter, *http.Request, string) error

func New(ctx context.Context, db *storage.Store, rt *harness.Runtime) (*API, string) {
	var random [16]byte
	rand.Read(random[:])
	code := hex.EncodeToString(random[:])
	a := &API{db: db, rt: rt, shutdown: ctx, code: sha256.Sum256([]byte(code)), expires: time.Now().Add(5 * time.Minute), mux: http.NewServeMux()}
	a.registerBook()
	a.route(revokeRoute, a.revoke)
	a.mux.HandleFunc("GET /health", func(w http.ResponseWriter, r *http.Request) {
		send(w, 200, map[string]any{"ok": true, "protocol_version": 1})
	})
	a.mux.HandleFunc("POST /v1/pairings/claim", a.pair)
	a.route("GET /v1/info", func(w http.ResponseWriter, r *http.Request, owner string) error {
		name := "Go · 个人助手"
		if rt.Demo() {
			name = "Go · 模拟环境"
		}
		info := map[string]any{"configured": true, "framework": "native", "demo": rt.Demo(), "chat_models": rt.ChatModels(), "memory": true, "stop_by_request": true, "expense_sync": true, "device_revoke": true, "device_id": owner}
		info["stop_signal"] = true
		info["research_notices"] = a.stopBackground != nil
		info["research_events"] = a.watchResults != nil
		info["focused_memory"] = true
		if a.stopBackground != nil {
			info["memory_index"] = true
			if a.libraryIndex {
				info["library_index"] = true
			}
			if models := rt.IndexedModels(); len(models) > 0 {
				info["indexed_models"] = models
				info["memory_selection"] = true
			}
		}
		if !rt.Demo() && slices.Contains(rt.ChatModels(), modelid.Flash) {
			info["recommended_model"] = modelid.Flash
		}
		if names := rt.VisionModels(); len(names) > 0 {
			info["vision_models"] = names
		}
		if name := rt.EmbeddingModel(); name != "" {
			info["embedding_model"] = name
			info["hybrid_models"] = rt.HybridModels()
		}
		send(w, 200, map[string]any{"protocol_version": 1, "project_name": name, "assistant": info})
		return nil
	})
	if len(rt.VisionModels()) > 0 {
		// Bound concurrent uploads and pixel decoding before the model queue.
		slots := make(chan struct{}, 2)
		a.route("POST /v2/image-chats", func(w http.ResponseWriter, r *http.Request, owner string) error {
			select {
			case slots <- struct{}{}:
				defer func() { <-slots }()
			default:
				return harness.ErrBusy
			}
			var req harness.ImageRequest
			if !decode(r, &req) {
				return harness.ErrInvalid
			}
			rec, err := rt.SubmitImage(r.Context(), owner, req)
			return reply(w, 202, rec, err)
		})
	}
	for _, path := range []string{"GET /v1/snapshot", "GET /v1/tasks"} {
		a.route(path, func(w http.ResponseWriter, r *http.Request, owner string) error {
			v, err := db.Snapshot(owner)
			return reply(w, 200, v, err)
		})
	}
	for _, kind := range []string{"chat", "task"} {
		path := "/v1/" + kind + "s"
		a.route("POST "+path, func(w http.ResponseWriter, r *http.Request, owner string) error {
			var cmd storage.Command
			if !decode(r, &cmd) {
				return harness.ErrInvalid
			}
			rec, err := rt.Submit(owner, kind, cmd)
			return reply(w, 202, rec, err)
		})
		a.route("GET "+path+"/{id}", func(w http.ResponseWriter, r *http.Request, owner string) error {
			rec, err := db.Get(owner, kind, r.PathValue("id"))
			return reply(w, 200, rec, err)
		})
		a.route("POST "+path+"/{id}/cancel", func(w http.ResponseWriter, r *http.Request, owner string) error {
			rec, err := rt.Cancel(owner, kind, r.PathValue("id"))
			return reply(w, 200, rec, err)
		})
	}
	a.route("POST /v2/chat-stops", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var in struct {
			Request string `json:"request_id"`
		}
		if !decode(r, &in) {
			return harness.ErrInvalid
		}
		rec, err := rt.StopChat(owner, in.Request)
		return reply(w, 200, map[string]any{"accepted": true, "request_id": in.Request, "chat": rec}, err)
	})
	a.route("POST /v1/tasks/{id}/approval", func(w http.ResponseWriter, r *http.Request, owner string) error {
		var input struct {
			Approval string `json:"approval_id"`
			Allow    *bool  `json:"allow"`
		}
		if !decode(r, &input) || input.Allow == nil || input.Approval == "" {
			return harness.ErrInvalid
		}
		err := rt.Decide(owner, r.PathValue("id"), input.Approval, *input.Allow)
		return reply(w, 200, map[string]bool{"accepted": true}, err)
	})
	a.route("GET /v1/events/history", a.events)
	a.route("GET /v1/events", a.events)
	return a, code
}

func decode(r *http.Request, out any) bool {
	d := json.NewDecoder(r.Body)
	d.DisallowUnknownFields()
	return d.Decode(out) == nil && d.Decode(new(any)) == io.EOF
}
func send(w http.ResponseWriter, code int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(value)
}
func reply(w http.ResponseWriter, status int, value any, err error) error {
	if err == nil {
		send(w, status, value)
	}
	return err
}
func fail(w http.ResponseWriter, code int, message string) {
	send(w, code, map[string]string{"error": message})
}
func problem(w http.ResponseWriter, err error) {
	var f *harness.Fault
	switch {
	case errors.As(err, &f):
		fail(w, f.Code, f.Message)
	case errors.Is(err, sql.ErrNoRows):
		fail(w, 404, "Not found")
	default:
		log.Print("service error: ", err)
		fail(w, 500, "Internal service error")
	}
}

// Before authentication each request consumes a slot in the address's
// untrusted pool. Only a verified request can transfer that slot to a
// per-device pool. Streaming updates must never prevent a stop request.
func (a *API) allow(r *http.Request, owner string) bool {
	ip, _, _ := net.SplitHostPort(r.RemoteAddr)
	key := "ip:" + ip
	credit := ""
	limit := 240
	if r.URL.Path == "/v1/pairings/claim" {
		key = "pair:" + ip
		limit = 5
	} else if owner != "" {
		credit = key
		key = "device:" + owner
		switch r.Pattern {
		case revokeRoute:
			key, limit = "revoke:"+owner, 5
		case indexBuildRoute:
			key, limit = "memory-index:"+owner, 12
		case indexLookupRoute:
			key, limit = "memory-lookup:"+owner, 30
		case indexNeighborRoute:
			key, limit = "memory-neighbor:"+owner, 30
		case "POST /v2/image-chats":
			key, limit = "images:"+owner, 12
		case "GET /v2/changes", "POST /v2/changes", "POST /v2/operations":
			key, limit = "book:"+owner, 240
		case "GET /v1/chats/{id}", "GET /v1/tasks/{id}":
			// A streaming turn can commit every 80 ms, or 750 updates/minute.
			key, limit = "updates:"+owner, 1200
		case "POST /v2/chat-stops", "POST /v1/chats/{id}/cancel", "POST /v1/tasks/{id}/cancel",
			"POST /v2/background/pause", "POST /v2/runs/{id}/commands", "POST /v2/goals/{id}/commands":
			key, limit = "stop:"+owner, 120
		}
	}
	return a.takeLimit(key, limit, credit)
}

func (a *API) takeLimit(key string, limit int, credit string) bool {
	a.limits.Lock()
	defer a.limits.Unlock()
	now := time.Now()
	if !now.Before(a.reset) {
		a.counts = make(map[string]int)
		a.reset = now.Add(time.Minute)
	}
	if credit != "" && a.counts[credit] > 0 {
		a.counts[credit]--
	}
	if a.counts[key] >= limit {
		return false
	}
	a.counts[key]++
	return true
}
func (a *API) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	if r.Header.Get("Origin") != "" {
		fail(w, 403, "Browser origins are not accepted")
		return
	}
	if !a.allow(r, "") {
		fail(w, 429, "Too many requests")
		return
	}
	limit := int64(65536)
	if r.Method == http.MethodPost && r.URL.Path == "/v2/image-chats" && len(a.rt.VisionModels()) > 0 {
		limit += 4 * ((harness.MaxImageBytes + 2) / 3)
	}
	if r.ContentLength > limit {
		fail(w, 413, "Request too large")
		return
	}
	r.Body = http.MaxBytesReader(w, r.Body, limit)
	a.mux.ServeHTTP(w, r)
}

func (a *API) pair(w http.ResponseWriter, r *http.Request) {
	var input struct{ Code, Name string }
	if !decode(r, &input) || strings.TrimSpace(input.Name) == "" || utf8.RuneCountInString(input.Name) > 80 || len(input.Code) > 128 {
		fail(w, 400, "Invalid pairing details")
		return
	}
	a.pairing.Lock()
	defer a.pairing.Unlock()
	hash := sha256.Sum256([]byte(input.Code))
	if !time.Now().Before(a.expires) || subtle.ConstantTimeCompare(hash[:], a.code[:]) != 1 {
		fail(w, 401, "Pairing code invalid or expired")
		return
	}
	var b [32]byte
	rand.Read(b[:])
	id, token := storage.ID(), base64.RawURLEncoding.EncodeToString(b[:])
	digest := sha256.Sum256([]byte(token))
	if _, err := a.db.DB.Exec("INSERT INTO devices(id,name,digest) VALUES(?,?,?)", id, input.Name, digest[:]); err != nil {
		problem(w, err)
		return
	}
	a.expires = time.Time{}
	send(w, 201, map[string]string{"device_id": id, "token": token})
}
func (a *API) route(pattern string, fn endpoint) {
	a.mux.HandleFunc(pattern, func(w http.ResponseWriter, r *http.Request) {
		token, ok := strings.CutPrefix(r.Header.Get("Authorization"), "Bearer ")
		if !ok || token == "" {
			fail(w, 401, "Device authentication required")
			return
		}
		hash := sha256.Sum256([]byte(token))
		owner, err := a.db.Authenticate(hash[:])
		if errors.Is(err, sql.ErrNoRows) {
			fail(w, 401, "Invalid device credential")
			return
		}
		if err != nil {
			problem(w, err)
			return
		}
		if !a.allow(r, owner) {
			fail(w, 429, "Too many requests")
			return
		}
		gate := a.guard(owner)
		if pattern != "GET /v1/events" && pattern != indexBuildRoute && pattern != indexLookupRoute && pattern != indexNeighborRoute {
			// A slow peer should not keep a read lease indefinitely.
			_ = http.NewResponseController(w).SetWriteDeadline(time.Now().Add(20 * time.Second))
			if pattern == revokeRoute {
				gate.mu.Lock()
				defer gate.mu.Unlock()
			} else {
				gate.mu.RLock()
				defer gate.mu.RUnlock()
			}
			if gate.revoked {
				fail(w, 401, "Invalid device credential")
				return
			}
		} else if gate.ctx.Err() != nil {
			fail(w, 401, "Invalid device credential")
			return
		}
		if err = fn(w, r, owner); err != nil {
			problem(w, err)
		}
	})
}

func (a *API) events(w http.ResponseWriter, r *http.Request, owner string) error {
	var cursor int64
	if q := r.URL.Query(); q.Has("after") {
		n, err := strconv.ParseUint(q.Get("after"), 10, 53)
		if err != nil {
			return harness.ErrInvalid
		}
		cursor = int64(n)
	}
	if r.URL.Path == "/v1/events/history" {
		events, err := a.db.Events(owner, cursor)
		return reply(w, 200, map[string]any{"events": events}, err)
	}
	conn, err := websocket.Accept(w, r, nil)
	if err != nil {
		return nil
	} // Accept already wrote the failure.
	defer conn.CloseNow()
	parent := a.guard(owner).ctx
	var ctx context.Context
	var controls chan bool
	if values := r.URL.Query()["interrupt"]; len(values) == 1 && values[0] == "1" {
		var cancel context.CancelFunc
		ctx, cancel = context.WithCancel(parent)
		defer cancel()
		conn.SetReadLimit(105) // "stop " followed by at most 100 ASCII bytes.
		if a.watchResults != nil {
			controls = make(chan bool, 1)
		}
		go a.listenForControls(ctx, cancel, conn, owner, controls)
	} else {
		ctx = conn.CloseRead(parent)
	}
	var changed <-chan struct{}
	var unsubscribe func()
	defer func() {
		if unsubscribe != nil {
			unsubscribe()
		}
	}()
	for {
		if ctx.Err() != nil {
			return nil
		}
		// Subscribe before reading to close the query-to-wait race.
		signal := a.db.Changes()
		batch, err := a.db.Events(owner, cursor)
		if err != nil {
			return nil
		}
		for _, e := range batch {
			if ctx.Err() != nil {
				return nil
			}
			sendCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			err = wsjson.Write(sendCtx, conn, e)
			cancel()
			if err != nil {
				return nil
			}
			cursor = e.Seq
		}
		if len(batch) == 100 {
			continue
		}
		select {
		case <-ctx.Done():
			return nil
		case <-signal:
		case enabled := <-controls:
			if enabled && changed == nil {
				changed, unsubscribe = a.watchResults(owner)
			} else if !enabled && unsubscribe != nil {
				unsubscribe()
				changed, unsubscribe = nil, nil
			}
		case <-changed:
			// A content-free invalidation has no durable sequence number.
			// Never advance or persist the chat/task replay cursor for it.
			sendCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
			err := conn.Write(sendCtx, websocket.MessageText, []byte(`{"event_seq":0,"type":"research.refresh","payload":{}}`))
			cancel()
			if err != nil {
				return nil
			}
		}
	}
}

// The result subscription and stop hint share one authenticated reader.
// The stop hint is one-way.
// Never send a reply on this channel. Only the normal HTTPS request has the
// authority to record an early stop or return a durable receipt. WSS hints
// have a separate per-device quota so they cannot exhaust the HTTP stop path.
func (a *API) listenForControls(ctx context.Context, cancel context.CancelFunc, conn *websocket.Conn, owner string, controls chan bool) {
	defer cancel()
	for {
		kind, payload, err := conn.Read(ctx)
		if err != nil || ctx.Err() != nil || kind != websocket.MessageText {
			return
		}
		frame := string(payload)
		if controls != nil && (frame == "research on" || frame == "research off") {
			if !a.takeLimit("watch:"+owner, 30, "") {
				return
			}
			// Coalesce toggles without blocking a later stop hint.
			select {
			case <-controls:
			default:
			}
			controls <- frame == "research on"
			continue
		}
		if !a.takeLimit("signal:"+owner, 120, "") {
			return
		}
		request, ok := strings.CutPrefix(frame, "stop ")
		if !ok || a.rt.SignalChatStop(owner, request) != nil {
			return
		}
	}
}
