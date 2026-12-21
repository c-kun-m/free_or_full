package memory

import (
	"database/sql"
	"errors"
	"fmt"
	"slices"
	"testing"
	"time"
)

func memorySpace(t *testing.T) *Store {
	t.Helper()
	m, e := Open(retrievalDB(t))
	if e != nil {
		t.Fatal(e)
	}
	return m
}
func fact(t *testing.T, m *Store, text string, p Profile) Entry {
	t.Helper()
	got, err := m.Save("phone", "", Edit{Text: text, Profile: &p})
	if err != nil {
		t.Fatal(err)
	}
	return got
}
func TestConflictDoesNotCertifyOldOrPrivateCorrection(t *testing.T) {
	m := memorySpace(t)
	a := fact(t, m, "我喜欢咖啡。", defaults())
	if a.ClaimKey != "偏好·咖啡" || a.Contested {
		t.Fatal(a)
	}
	p := defaults()
	p.Private = true
	b := fact(t, m, "我现在不喜欢咖啡", p)
	if !b.Contested || a.ClaimKey != b.ClaimKey || b.ClaimValue == a.ClaimValue {
		t.Fatal(a, b)
	}
	for _, q := range []string{"咖啡", "咖"} {
		if items, e := Recall(m.DB, "phone", q); e != nil || len(items) != 0 {
			t.Fatal("conflicted leak", items, e)
		}
		if items, e := RecallLocal(m.DB, "phone", q); e != nil || len(items) != 0 {
			t.Fatal(items, e)
		}
	}
	related, e := m.Related("phone", b.ID)
	if e != nil || len(related) != 1 || related[0].Reason != "conflict" || related[0].Entry.ID != a.ID {
		t.Fatal(related, e)
	}
	queue, e := m.Browse("phone", "", "review", 0)
	if e != nil || len(queue) != 2 {
		t.Fatal(queue, e)
	}
	cmd := Manage{Action: "choose", Version: 1, Other: a.ID, OtherVersion: 2}
	if _, e = m.Manage("phone", b.ID, cmd); e != Conflict {
		t.Fatal(e)
	}
	cmd.OtherVersion = 1
	resolved, e := m.Manage("phone", b.ID, cmd)
	if e != nil || resolved.Contested || !resolved.Profile.Private {
		t.Fatal(resolved, e)
	}
	if items, e := Recall(m.DB, "phone", "咖啡"); e != nil || len(items) != 0 {
		t.Fatal(items, e)
	}
	if items, e := RecallLocal(m.DB, "phone", "咖啡"); e != nil || !slices.Equal(items, []string{b.Text}) {
		t.Fatal(items, e)
	}
	old, e := m.Get("phone", a.ID)
	if e != nil || !old.Archived || old.Version != 2 {
		t.Fatal(old, e)
	}
	if _, e = m.Manage("phone", a.ID, Manage{Action: "restore", Version: 2}); e != nil {
		t.Fatal(e)
	}
	if items, e := Recall(m.DB, "phone", "咖啡"); e != nil || len(items) != 0 {
		t.Fatal(items, e)
	}
}

func TestOfflineCopyPrioritizesPinnedOverRecentAndFiltersIneligible(t *testing.T) {
	m := memorySpace(t)
	p := defaults()
	p.Pinned = true
	first := fact(t, m, "旧记录依然要放在手机上", p)
	for i := range 105 {
		fact(t, m, fmt.Sprintf("记录 %d", i), defaults())
	}
	fact(t, m, "我喜欢茶", p)
	fact(t, m, "我不喜欢茶", p)
	p.Private = true
	fact(t, m, "不应出现在手机副本", p)
	p.Private = false
	p.Certainty = "tentative"
	fact(t, m, "有待确认", p)
	copy, err := m.Browse("phone", "", "offline", 0)
	if err != nil || len(copy) != 50 || copy[0].ID != first.ID {
		t.Fatal("invalid offline snapshot", len(copy), err)
	}
	for _, entry := range copy[1:] {
		if entry.Profile.Pinned || entry.Profile.Private || entry.Contested {
			t.Fatal(entry)
		}
	}
	if _, err = m.Browse("phone", "", "offline", 50); err != Invalid {
		t.Fatal(err)
	}
}

func TestLabelsLinksDuplicatesLocksAndIsolation(t *testing.T) {
	m := memorySpace(t)
	p := defaults()
	p.Tags = []string{" Study ", "study", "读书"}
	first := fact(t, m, "周末去图书馆", p)
	second := fact(t, m, "计划阅读历史书", p)
	p.Tags = []string{}
	duplicate := fact(t, m, " 周末去图书馆 ", p)
	if !duplicate.Duplicate || len(first.Profile.Tags) != 2 {
		t.Fatal(duplicate, first)
	}
	a, err := m.Related("phone", first.ID)
	if err != nil || len(a) != 2 || a[0].Reason != "duplicate" || a[1].Reason != "tag" {
		t.Fatal(a, err)
	}
	if _, err = m.Related("second", first.ID); !errors.Is(err, sql.ErrNoRows) {
		t.Fatal("wrong owner", err)
	}
	found, e := m.Browse("phone", "Study", "active", 0)
	if e != nil || len(found) != 2 {
		t.Fatal(found, e)
	}
	if hits, e := Recall(m.DB, "phone", "读书"); e != nil || len(hits) != 2 {
		t.Fatal(hits, e)
	}
	link := Manage{Action: "link", Version: first.Version, Other: second.ID, OtherVersion: 1}
	other, e := m.Save("second", "", Edit{Text: "another phone"})
	if e != nil {
		t.Fatal(e)
	}
	link.Other = other.ID
	if _, e = m.Manage("phone", first.ID, link); !errors.Is(e, sql.ErrNoRows) {
		t.Fatal("linked across owner", e)
	}
	link.Other = second.ID
	connected, e := m.Manage("phone", first.ID, link)
	if e != nil || connected.Version != 2 {
		t.Fatal(e)
	}
	a, e = m.Related("phone", second.ID)
	if e != nil || len(a) < 1 || a[0].Entry.ID != first.ID || !a[0].Linked {
		t.Fatal(a, e)
	}
	locked, e := m.Manage("phone", first.ID, Manage{Action: "lock", Version: connected.Version})
	if e != nil || !locked.Locked {
		t.Fatal(locked, e)
	}
	if _, e = m.Save("phone", first.ID, Edit{Version: locked.Version, Text: "changed"}); e != Locked {
		t.Fatal(e)
	}
	if _, e = m.Remove("phone", first.ID, false); e != Locked {
		t.Fatal(e)
	}
	if _, e = m.Manage("phone", first.ID, Manage{Action: "unlock", Version: locked.Version}); e != nil {
		t.Fatal(e)
	}
	if _, e = m.Remove("phone", first.ID, false); e != nil {
		t.Fatal(e)
	}
	for _, table := range []string{"memory_links", "memory_tags"} {
		pred := "id=?1"
		if table == "memory_links" {
			pred = "a=?1 OR b=?1"
		}
		var n int
		if err = m.DB.QueryRow("SELECT count(*) FROM "+table+" WHERE "+pred, first.ID).Scan(&n); err != nil || n != 0 {
			t.Fatal(table, n, err)
		}
	}
	if items, err := m.Browse("phone", "", "review", 0); err != nil || len(items) != 0 {
		t.Fatal(items, err)
	}
}

func TestPriorityAndExpiryOnBothRecallPaths(t *testing.T) {
	m := memorySpace(t)
	p := defaults()
	p.Pinned = true
	a := fact(t, m, "项目资料 置顶", p)
	for i := 0; i < 25; i++ {
		fact(t, m, fmt.Sprintf("项目资料 %d", i), defaults())
	}
	p.Expires = time.Now().Add(-time.Minute).UnixMilli()
	fact(t, m, "项目资料 已过期", p)
	p.Expires = 0
	p.Certainty = "tentative"
	fact(t, m, "项目资料 待确认", p)
	p = defaults()
	p.Pinned = true
	p.Importance = 3
	p.Private = true
	local := fact(t, m, "项目资料 仅本地", p)
	for _, q := range []string{"项", "项目资料", "项目资料 +unknownword"} {
		hits, e := Recall(m.DB, "phone", q)
		if e != nil || len(hits) != 4 || hits[0] != a.Text || slices.Contains(hits, local.Text) {
			t.Fatal(hits, e)
		}
		hits, e = RecallLocal(m.DB, "phone", q)
		if e != nil || len(hits) != 4 || hits[0] != local.Text || hits[1] != a.Text {
			t.Fatal(hits, e)
		}
	}
	if hits, e := m.Browse("phone", "", "archive", 0); e != nil || len(hits) != 1 {
		t.Fatal(hits, e)
	}
	if hits, e := m.Browse("phone", "", "review", 0); e != nil || len(hits) != 2 {
		t.Fatal(hits, e)
	}
	if _, e := m.Browse("phone", "", "unsupported", 0); e != Invalid {
		t.Fatal(e)
	}
}
func TestExplicitTopicAndInvalidMetadataRollBack(t *testing.T) {
	m := memorySpace(t)
	p := defaults()
	p.Topic = "上班地点"
	p.Value = "东区"
	east := fact(t, m, "东区办公室", p)
	p.Value = "西区"
	west := fact(t, m, "西区办公室", p)
	if !west.Contested {
		t.Fatal(west)
	}
	p.Tags = []string{" "}
	if _, e := m.Save("phone", east.ID, Edit{Text: "another", Version: 1, Profile: &p}); e != Invalid {
		t.Fatal(e)
	}
	after, e := m.Get("phone", east.ID)
	if e != nil || after.Version != 1 || !after.Contested || after.Text != east.Text {
		t.Fatal(after, e)
	}
	p.Tags = nil
	p.Value = ""
	if _, e = m.Save("phone", "", Edit{Text: "new", Profile: &p}); e != Invalid {
		t.Fatal(e)
	}
	if hits, e := m.List("phone", ""); e != nil || len(hits) != 2 {
		t.Fatal(hits, e)
	}
}

func TestRecallLabelsBoundToOwnerFullBodyAndCurrentEligibility(t *testing.T) {
	m := memorySpace(t)
	const text = "早餐选择 Sun Tea。"
	for i, kind := range []string{"public", "private", "expired", "tentative", "archived"} {
		p := defaults()
		p.Tags = []string{kind}
		switch kind {
		case "private":
			p.Private = true
		case "tentative":
			p.Certainty = "tentative"
		case "expired":
			p.Expires = time.Now().Add(-time.Hour).UnixMilli()
		}
		entry := fact(t, m, text, p)
		if kind == "archived" {
			if _, err := m.Manage("phone", entry.ID, Manage{Action: "archive", Version: entry.Version}); err != nil {
				t.Fatal(i, err)
			}
		}
	}
	assert := func(owner, body string, local bool, want ...string) {
		t.Helper()
		got, err := RecallLabels(t.Context(), m.DB, owner, body, local)
		slices.Sort(got)
		if err != nil || !slices.Equal(got, want) {
			t.Fatal(got, err, want)
		}
	}
	assert("phone", text, false, "public")
	assert("phone", text, true, "private", "public")
	assert("phone", "早餐选择 Sun", true)
	assert("phone", "早餐选择 SUN  Tea。", false)
	assert("other", text, true)

	p := defaults()
	p.Tags = []string{"旧说法"}
	conflict := fact(t, m, "我喜欢咖啡。", p)
	assert("phone", conflict.Text, false, "旧说法")
	p.Private = true
	fact(t, m, "我现在不喜欢咖啡", p)
	assert("phone", conflict.Text, false)
	assert("phone", conflict.Text, true)
}
