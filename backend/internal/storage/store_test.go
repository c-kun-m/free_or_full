package storage

import (
	"path/filepath"
	"testing"
)

func TestAtomicReplayAndRecovery(t *testing.T) {
	file := filepath.Join(t.TempDir(), "db.sqlite")
	s, err := Open(file)
	if err != nil {
		t.Fatal(err)
	}
	defer s.DB.Close()
	if _, err = s.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01'),('b','b',x'02')"); err != nil {
		t.Fatal(err)
	}
	chat := Record{ID: ID(), Device: "a", Command: Command{RequestID: "r"}, Chat: &Chat{TaskIDs: []string{}}, Status: "running"}
	first := s.Changes()
	if err = s.Save(&chat, []byte("a")); err != nil {
		t.Fatal(err)
	}
	select {
	case <-first:
	default:
		t.Fatal("acceptance deferred after commit")
	}
	later := s.Changes()
	s.notify(first)
	select {
	case <-later:
		t.Fatal("stale timer generated a duplicate notification")
	default:
	}
	stale := chat
	for i := 0; i < 140; i++ {
		if err = s.Save(&chat, nil); err != nil {
			t.Fatal(err)
		}
	}
	if s.Save(&stale, nil) == nil {
		t.Fatal("allowed stale writer")
	}
	task := Record{ID: ID(), Device: "b", Command: Command{RequestID: "r"}, Task: &Task{Approval: &Approval{ID: "expired"}}, Status: "waiting_approval"}
	if err = s.Save(&task, []byte("b")); err != nil {
		t.Fatal(err)
	}
	verify := func(s *Store, count int) {
		events, err := s.Events("a", 0)
		if err != nil || len(events) != 100 {
			t.Fatalf("page 1: %d, %v", len(events), err)
		}
		tail, err := s.Events("a", events[99].Seq)
		if err != nil || len(tail) != count-100 {
			t.Fatalf("page 2: %d, %v", len(tail), err)
		}
		for i, e := range append(events, tail...) {
			if e.Payload.ChatID != chat.ID || e.Payload.Version != i+1 {
				t.Fatalf("wrong event %#v", e)
			}
		}
		snap, err := s.Snapshot("a")
		if err != nil || snap.Cursor != tail[len(tail)-1].Seq || len(snap.Tasks) != 0 || len(snap.Chats) != 1 {
			t.Fatalf("snapshot %#v, %v", snap, err)
		}
	}
	verify(s, 141)
	if err = s.DB.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(file)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.DB.Close()
	verify(reopened, 142)
	r, err := reopened.Get("a", "chat", chat.ID)
	if err != nil || r.Status != "cancelled" {
		t.Fatalf("chat %#v %v", r, err)
	}
	r, err = reopened.Get("b", "task", task.ID)
	if err != nil || r.Status != "unknown" || r.Approval != nil {
		t.Fatalf("task %#v %v", r, err)
	}
}
