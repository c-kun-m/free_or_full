package storage

import (
	"database/sql"
	"database/sql/driver"
	"errors"
	"path/filepath"
	"testing"
)

// ErrBadConn makes database/sql discard the physical connection while
// leaving the Store and its prepared statements alive, as after a fault.
// Reinitialization must not replay startup recovery on an active chat.
func TestReplacementConnectionKeepsStoreInvariants(t *testing.T) {
	path := filepath.Join(t.TempDir(), "用户数据 #1.sqlite")
	s, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer s.DB.Close()
	if _, err = s.DB.Exec("INSERT INTO devices(id,name,digest) VALUES('a','a',x'01'),('b','b',x'02')"); err != nil {
		t.Fatal(err)
	}
	if err = s.Revoke("b"); err != nil {
		t.Fatal(err)
	}
	chat := Record{ID: ID(), Device: "a", Command: Command{RequestID: "req"}, Chat: &Chat{TaskIDs: []string{}}, Status: "running"}
	if err = s.Save(&chat, []byte("request digest")); err != nil {
		t.Fatal(err)
	}

	for cycle := range 3 {
		if cycle > 0 {
			conn, err := s.DB.Conn(t.Context())
			if err != nil {
				t.Fatal(err)
			}
			err = conn.Raw(func(any) error { return driver.ErrBadConn })
			_ = conn.Close()
			if !errors.Is(err, driver.ErrBadConn) {
				t.Fatal("fault was not injected", err)
			}
		}
		var journal, locking string
		var durable, foreign int
		for _, check := range []struct {
			key  string
			dest any
		}{
			{"journal_mode", &journal}, {"synchronous", &durable}, {"locking_mode", &locking}, {"foreign_keys", &foreign},
		} {
			if err := s.DB.QueryRow("PRAGMA " + check.key).Scan(check.dest); err != nil {
				t.Fatal("connection unavailable after reset", err)
			}
		}
		if journal != "wal" || durable != 2 || locking != "exclusive" || foreign != 1 {
			t.Errorf("cycle %d: journal=%s sync=%d lock=%s foreign_keys=%d", cycle, journal, durable, locking, foreign)
		}
		if owner, err := s.Authenticate([]byte{1}); err != nil || owner != "a" {
			t.Fatal("valid owner unavailable", err)
		}
		if _, err := s.Authenticate([]byte{2}); !errors.Is(err, sql.ErrNoRows) {
			t.Fatal("revoked credential accepted", err)
		}
		if _, err := s.Get("b", "chat", chat.ID); !errors.Is(err, sql.ErrNoRows) {
			t.Fatal("wrong owner read a chat", err)
		}
		if got, err := s.Get("a", "chat", chat.ID); err != nil || got.Status != "running" || got.Version != chat.Version {
			t.Fatal("live chat was treated as an interrupted startup task", err)
		}
		if _, err := s.DB.Exec("INSERT INTO stopped_chats(owner,request) VALUES('missing',?)", ID()); err == nil {
			t.Errorf("cycle %d: allowed a stop for a nonexistent device", cycle)
		}
		if err = s.Save(&chat, nil); err != nil {
			t.Fatal("cannot update after reconnect", err)
		}
		if events, err := s.Events("a", 0); err != nil || len(events) != cycle+2 {
			t.Fatal("lost event", err, len(events))
		}
	}
	if _, err := OfflineDevices(path, ""); err == nil {
		t.Fatal("exclusive lock lost after replacement")
	}
	if err := s.DB.Close(); err != nil {
		t.Fatal(err)
	}
	reopened, err := Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer reopened.DB.Close()
	if events, err := reopened.Events("a", 0); err != nil || len(events) != 5 || events[4].Payload.Status != "cancelled" {
		t.Fatal("restart must recover the active chat exactly once", err, len(events))
	}
}
