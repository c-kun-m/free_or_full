package gateway

import (
	"path/filepath"
	"testing"

	"phoneassistant/internal/storage"
)

func TestStopBeforePostSurvivesRestartAndIsOwnerScoped(t *testing.T) {
	path := filepath.Join(t.TempDir(), "break.sqlite")
	c, code, stop := service(t, path)
	c.pair(code)
	cmd := storage.Command{RequestID: "delayed", Prompt: "hold"}
	req := map[string]string{"request_id": cmd.RequestID}
	c.call("POST", "/v2/chat-stops", map[string]string{"request_id": "../x"}, 400, nil)
	var ack struct {
		Accepted bool
		Request  string `json:"request_id"`
		Chat     *storage.Record
	}
	for range 2 {
		c.call("POST", "/v2/chat-stops", req, 200, &ack)
		if !ack.Accepted || ack.Request != "delayed" || ack.Chat != nil {
			t.Fatal(ack)
		}
	}
	stop()
	next, secondCode, quit := service(t, path)
	defer quit()
	next.token = c.token
	next.call("POST", "/v1/chats", cmd, 409, nil)
	var snapshot struct{ Chats []storage.Record }
	next.call("GET", "/v1/snapshot", nil, 200, &snapshot)
	if len(snapshot.Chats) != 0 {
		t.Fatal("stopped before receipt still ran")
	}
	next.pair(secondCode)
	var record storage.Record
	next.call("POST", "/v1/chats", cmd, 202, &record)
	if record.Status != "running" {
		t.Fatal(record)
	}
	next.call("POST", "/v2/chat-stops", req, 200, &ack)
	if !ack.Accepted || ack.Chat == nil || ack.Chat.ID != record.ID || ack.Chat.Status != "cancelled" {
		t.Fatal(ack)
	}
	next.call("POST", "/v1/chats", cmd, 202, &record)
	if record.Status != "cancelled" {
		t.Fatal("replayed an interrupted request")
	}
}
