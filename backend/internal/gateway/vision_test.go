package gateway

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"image"
	"image/jpeg"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"phoneassistant/internal/harness"
	"phoneassistant/internal/modelid"
	"phoneassistant/internal/storage"
)

type visionProbe struct {
	received chan harness.Input
	stopped  chan struct{}
}

func (p *visionProbe) VisionModels() []string {
	return []string{"ollama/eye", "openai/blocked", "ollama/unknown", modelid.Flash, modelid.Pro}
}
func (p *visionProbe) Generate(ctx context.Context, in harness.Input, emit func(string) error) (harness.Response, error) {
	p.received <- in
	if err := emit("水杯"); err != nil {
		return harness.Response{}, err
	}
	<-ctx.Done()
	close(p.stopped)
	return harness.Response{}, ctx.Err()
}

func testJPEG(t *testing.T, width int) []byte {
	t.Helper()
	var b bytes.Buffer
	if err := jpeg.Encode(&b, image.NewGray(image.Rect(0, 0, width, 16)), nil); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func TestImageChatPrivateDeliveryAndStop(t *testing.T) {
	const path = "/v2/image-chats"
	db, err := storage.Open(filepath.Join(t.TempDir(), "local.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	p := &visionProbe{make(chan harness.Input, 4), make(chan struct{})}
	rt := harness.NewLive(db, p, []string{"ollama/eye", "ollama/blind", "openai/blocked"})
	defer rt.Close()
	api, code := New(t.Context(), db, rt)
	c := &client{t: t, api: api}
	req := harness.ImageRequest{RequestID: "photo1", ModelID: "ollama/eye", Prompt: "图中是什么", JPEG: testJPEG(t, 16)}
	c.call("POST", path, req, 401, nil)
	c.pair(code)
	var info struct {
		Assistant struct {
			Vision []string `json:"vision_models"`
		}
	}
	c.call("GET", "/v1/info", nil, 200, &info)
	if !slices.Equal(info.Assistant.Vision, []string{"ollama/eye"}) {
		t.Fatal("weak allow list")
	}
	c.call("POST", "/v1/chats", req, 400, nil)
	// Use a large synthetic metadata tail to exercise the separate upload limit.
	secret := strings.Repeat("synthetic-geotag", 5000)
	req.JPEG = append(req.JPEG, secret...)
	c.call("POST", "/v1/chats", req, 413, nil)
	c.call("POST", "/v1/tasks", req, 413, nil)
	c.call("POST", path, strings.Repeat("x", 2<<20), 413, nil)
	var turn storage.Record
	c.call("POST", path, req, 202, &turn)
	if !turn.Temporary || turn.UseMemory || turn.Chat == nil || !turn.HasImage || turn.Prompt != req.Prompt {
		t.Fatalf("bad receipt %+v", turn)
	}
	select {
	case in := <-p.received:
		if bytes.Contains(in.ImageJPEG, []byte("synthetic-geotag")) || len(in.History) != 0 || in.Prompt != req.Prompt ||
			in.Model != "ollama/eye" || in.ToolResult != "" {
			t.Fatal("unsafe model input")
		}
		if _, err := jpeg.Decode(bytes.NewReader(in.ImageJPEG)); err != nil {
			t.Fatal(err)
		}
		payload, _ := json.Marshal(in)
		if bytes.Contains(payload, []byte(base64.StdEncoding.EncodeToString(in.ImageJPEG))) {
			t.Fatal("image in serializable input")
		}
	case <-time.After(3 * time.Second):
		t.Fatal("model not called")
	}
	var again storage.Record
	c.call("POST", path, req, 202, &again)
	if again.ID != turn.ID {
		t.Fatal("retry changed identity")
	}
	other := req
	other.JPEG = testJPEG(t, 16)
	c.call("POST", path, other, 409, nil)
	c.call("POST", "/v1/chats", turn.Command, 409, nil)
	var stopped storage.Record
	c.call("POST", "/v1/chats/"+turn.ID+"/cancel", nil, 200, &stopped)
	if stopped.Status != "cancelled" || !stopped.HasImage {
		t.Fatal("unconfirmed stop")
	}
	select {
	case <-p.stopped:
	case <-time.After(2 * time.Second):
		t.Fatal("model did not stop")
	}
	c.call("POST", path, req, 202, &again)
	if again.ID != turn.ID || again.Status != "cancelled" || len(p.received) != 0 {
		t.Fatal("image resubmitted")
	}
	if history, err := db.Recent(turn.Device, turn.ConversationID, turn.ModelID); err != nil || len(history) != 0 {
		t.Fatal("history leaked")
	}
	var stored []byte
	if err := db.DB.QueryRow("SELECT body FROM records WHERE id=?", turn.ID).Scan(&stored); err != nil {
		t.Fatal(err)
	}
	var snapshot storage.Snapshot
	c.call("GET", "/v1/snapshot", nil, 200, &snapshot)
	encoded, _ := json.Marshal(snapshot)
	for _, wire := range [][]byte{stored, encoded} {
		if !bytes.Contains(wire, []byte(`"has_image":true`)) || bytes.Contains(wire, []byte("jpeg")) ||
			bytes.Contains(wire, []byte("/9j/")) || bytes.Contains(wire, []byte("synthetic-geotag")) || len(wire) > 1800 {
			t.Fatal("stored attachment")
		}
	}
	for _, bad := range []string{"ollama/blind", "openai/blocked"} {
		other.ModelID = bad
		c.call("POST", path, other, 403, nil)
	}
	other.ModelID = req.ModelID
	for _, bad := range [][]byte{nil, []byte("broken"), testJPEG(t, 1537), req.JPEG[:16]} {
		other.JPEG = bad
		c.call("POST", path, other, 400, nil)
	}
	c.call("POST", path, map[string]any{"use_memory": true}, 400, nil)
}

func TestImageChatOffByDefault(t *testing.T) {
	c, code, stop := service(t, filepath.Join(t.TempDir(), "demo.sqlite"))
	defer stop()
	c.pair(code)
	c.call("POST", "/v2/image-chats", map[string]string{}, 404, nil)
	var body struct{ Assistant map[string]any }
	c.call("GET", "/v1/info", nil, 200, &body)
	if _, ok := body.Assistant["vision_models"]; ok {
		t.Fatal("demo advertised vision")
	}
}

func TestDeepSeekPhotoRequiresMatchingConsentAndCannotReplay(t *testing.T) {
	db, err := storage.Open(filepath.Join(t.TempDir(), "cloud.sqlite"))
	if err != nil {
		t.Fatal(err)
	}
	defer db.DB.Close()
	p := &visionProbe{make(chan harness.Input, 4), make(chan struct{})}
	rt := harness.NewLive(db, p, []string{modelid.Flash, modelid.Pro, "ollama/eye"})
	defer rt.Close()
	api, code := New(t.Context(), db, rt)
	c := &client{t: t, api: api}
	c.pair(code)
	if !slices.Equal(rt.VisionModels(), []string{"ollama/eye", modelid.Flash}) {
		t.Fatal("unapproved model for photos")
	}
	const path = "/v2/image-chats"
	req := harness.ImageRequest{RequestID: "one-image", ModelID: modelid.Flash, Prompt: "what?", JPEG: append(testJPEG(t, 16), []byte("private-tail")...)}
	c.call("POST", path, req, 403, nil)
	req.CloudConsent = true
	for _, name := range []string{modelid.Pro, "ollama/eye"} {
		bad := req
		bad.ModelID = name
		c.call("POST", path, bad, 403, nil)
	}
	var turn, again storage.Record
	c.call("POST", path, req, 202, &turn)
	select {
	case in := <-p.received:
		if in.Model != modelid.Flash || len(in.ImageJPEG) == 0 || bytes.Contains(in.ImageJPEG, []byte("private-tail")) || len(in.History) > 0 ||
			in.MemoryAllowed != nil || in.ReportUsage == nil || !turn.Temporary || !turn.HasImage {
			t.Fatal("image not isolated")
		}
	case <-time.After(2 * time.Second):
		t.Fatal("missing single dispatch")
	}
	c.call("POST", path, req, 202, &again)
	if again.ID != turn.ID || len(p.received) > 0 {
		t.Fatal("image uploaded twice")
	}
	req.CloudConsent = false
	c.call("POST", path, req, 403, nil)
	c.call("POST", "/v1/chats/"+turn.ID+"/cancel", nil, 200, nil)
}
