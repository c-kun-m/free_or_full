package research

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf8"
)

func put(t testing.TB, dir, name, value string) {
	t.Helper()
	if err := os.WriteFile(filepath.Join(dir, name), []byte(value), 0600); err != nil {
		t.Fatal(err)
	}
}
func library(t testing.TB, dir string) *Library {
	t.Helper()
	l, err := New(dir)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { l.Close() })
	return l
}
func lookup(t testing.TB, l *Library, text string) []Hit {
	t.Helper()
	hits, err := l.Search(t.Context(), text)
	if err != nil {
		t.Fatal(err)
	}
	return hits
}

func TestChineseAndEnglishRanking(t *testing.T) {
	dir := t.TempDir()
	put(t, dir, "番茄生长.md", strings.Repeat("植物成长。", 200)+"番茄需要多少阳光？\n幼苗需充足光照。"+strings.Repeat("其他问题。", 150))
	put(t, dir, "generic.txt", strings.Repeat("番茄是水果。", 100))
	put(t, dir, "oranges.MD", "Oranges grow near the coast.")
	put(t, dir, "plants.TXT", "Tomatoes need six hours of sunlight.")
	put(t, dir, "sketch.txt", "Cherry tomatoes need sun.")
	put(t, dir, "task-tracker.txt", "Slovakia 猫咪观察日记")
	l := library(t, dir)
	hits := lookup(t, l, "番茄生长需要多少阳光？")
	if len(hits) != 2 || hits[0].Title != "番茄生长.md" || !strings.Contains(hits[0].Snippet, "需充足光照") {
		t.Fatal(hits)
	}
	if !utf8.ValidString(hits[0].Snippet) || utf8.RuneCountInString(hits[0].Snippet) > maxSnippet {
		t.Fatal("invalid snippet")
	}
	hits = lookup(t, l, "How much SUNLIGHT do tomatoes need?")
	if len(hits) != 2 || hits[0].Title != "plants.TXT" {
		t.Fatal(hits)
	}
	if hits = lookup(t, l, "orange"); len(hits) != 0 {
		t.Fatal("matched word fragment", hits)
	}
	if hits = lookup(t, l, "猫"); len(hits) != 1 || hits[0].Title != "task-tracker.txt" {
		t.Fatal("single character query or false credential match", hits)
	}
	raw, err := json.Marshal(lookup(t, l, "oranges"))
	if err != nil || string(raw) != `[{"title":"oranges.MD","snippet":"Oranges grow near the coast."}]` {
		t.Fatal("unexpected return structure")
	}
}

func TestStableTiesAndFreshResults(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{"d.md", "c.md", "a.md", "b.md"} {
		put(t, dir, name, "Seedling care")
	}
	l := library(t, dir)
	before := lookup(t, l, "seedling")
	if len(before) != 3 || before[0].Title != "a.md" || before[2].Title != "c.md" {
		t.Fatal(before)
	}
	if got := lookup(t, l, "seedling seedling"); !reflect.DeepEqual(got, before) {
		t.Fatal("non-deterministic search", got)
	}
	if err := os.Remove(filepath.Join(dir, "a.md")); err != nil {
		t.Fatal(err)
	}
	put(t, dir, "b.md", "Replaced")
	if got := lookup(t, l, "seedling"); len(got) != 2 || got[0].Title != "c.md" {
		t.Fatal("removed or edited file remained visible", got)
	}
}

func TestRejectFileReplacedDuringScan(t *testing.T) {
	dir := t.TempDir()
	put(t, dir, "public.txt", "same size")
	l := library(t, dir)
	original, err := l.root.Lstat("public.txt")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.Rename(filepath.Join(dir, "public.txt"), filepath.Join(dir, "original.txt")); err != nil {
		t.Fatal(err)
	}
	put(t, dir, "public.txt", "different")
	if value := l.read("public.txt", original, make([]byte, original.Size())); value != "" {
		t.Fatal("opened a replacement file")
	}
}

func TestSkipSensitiveHiddenAndUnsupported(t *testing.T) {
	dir := t.TempDir()
	for _, name := range []string{".hidden.txt", "summary.log", "credentials.TXT", "keys.md", "PRIVATE.md", "密码.txt", "notes.env.md", "account-backup.txt"} {
		put(t, dir, name, "seedling")
	}
	for i, body := range []string{
		"seedling\x00binary", "seedling\xff", "seedling\u202ehidden", "seedling " + strings.Repeat("x", maxFileBytes),
		"seedling\n" + strings.Repeat("ordinary paragraph ", 80) + "sk-" + strings.Repeat("X", 40),
		"seedling\nAPI_KEY=placeholder", "seedling Authorization: Bearer dummy", "seedling -----BEGIN RSA PRIVATE KEY-----",
		"seedling /home/operator/secret", "seedling C:\\Users\\person\\folder", "seedling ~/.config", "seedling file:///tmp/test",
		"seedling token = abc", "seedling \"secret\": \"value\"",
	} {
		put(t, dir, fmt.Sprintf("doc%d.txt", i), body)
	}
	sub := filepath.Join(dir, "child")
	if err := os.Mkdir(sub, 0700); err != nil {
		t.Fatal(err)
	}
	put(t, sub, "notes.md", "seedling")
	put(t, dir, "allowed.txt", "Seedling https://example.test/flowers")
	l := library(t, dir)
	if hits := lookup(t, l, "seedling"); len(hits) != 1 || hits[0].Title != "allowed.txt" {
		t.Fatal(hits)
	}
	for _, name := range []string{"../ok.md", "notes.txt:other.md", "hi\\ok.md", " notes.txt", strings.Repeat("长", maxNameBytes) + ".md"} {
		if publicName(name) {
			t.Error("accepted unsafe name", name)
		}
	}
}

func TestConfinedLinksAndQueries(t *testing.T) {
	outside := t.TempDir()
	dir := t.TempDir()
	put(t, outside, "source.txt", "cactus")
	if err := os.Link(filepath.Join(outside, "source.txt"), filepath.Join(dir, "visible.md")); err != nil {
		t.Fatal(err)
	}
	l := library(t, dir)
	for _, q := range []string{"cactus", "../source.txt cactus", filepath.Join(outside, "source.txt")} {
		if hits := lookup(t, l, q); len(hits) != 0 {
			t.Fatal("escaped directory", hits)
		}
	}
	if _, err := New(filepath.Join(outside, "source.txt")); !errors.Is(err, ErrUnavailable) || strings.Contains(err.Error(), outside) {
		t.Fatal("invalid directory or leaked path", err)
	}
	if _, err := New(""); !errors.Is(err, ErrUnavailable) {
		t.Fatal(err)
	}
	t.Run("symlinks", func(t *testing.T) {
		if err := os.Symlink(filepath.Join(outside, "source.txt"), filepath.Join(dir, "outside.md")); err != nil {
			t.Skipf("symlink not available: %v", err)
		}
		put(t, dir, ".hidden.md", "cactus")
		if err := os.Symlink(".hidden.md", filepath.Join(dir, "inside.txt")); err != nil {
			t.Fatal(err)
		}
		if hits := lookup(t, l, "cactus"); len(hits) > 0 {
			t.Fatal("followed links", hits)
		}
		alias := filepath.Join(t.TempDir(), "alias")
		if err := os.Symlink(dir, alias); err != nil {
			t.Fatal(err)
		}
		if _, err := New(alias); !errors.Is(err, ErrUnavailable) {
			t.Fatal("accepted linked root", err)
		}
	})
}

func TestLimitsAndCancellation(t *testing.T) {
	for _, tc := range []struct {
		name, ext   string
		count, size int
	}{
		{"entries", "log", maxEntries + 1, 10}, {"documents", "txt", maxFiles + 1, 10},
		{"bytes", "md", maxTotalBytes/maxFileBytes + 1, maxFileBytes},
	} {
		t.Run(tc.name, func(t *testing.T) {
			dir := t.TempDir()
			body := "seedling " + strings.Repeat("a", tc.size-9)
			for i := range tc.count {
				put(t, dir, fmt.Sprintf("%03d.%s", i, tc.ext), body)
			}
			hits, err := library(t, dir).Search(t.Context(), "seedling")
			if hits != nil || !errors.Is(err, ErrLimit) {
				t.Fatal("partial or unbounded result", err)
			}
		})
	}
	l := library(t, t.TempDir())
	for _, q := range []string{"  ", "\xff", strings.Repeat("a", maxQueryBytes+1)} {
		if _, err := l.Search(t.Context(), q); !errors.Is(err, ErrQuery) {
			t.Fatal(err)
		}
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := l.Search(ctx, "test"); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	l.scanning <- struct{}{}
	defer func() { <-l.scanning }()
	ctx, cancel = context.WithTimeout(t.Context(), 20*time.Millisecond)
	defer cancel()
	if _, err := l.Search(ctx, "test"); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatal(err)
	}
}

func TestConcurrentRead(t *testing.T) {
	dir := t.TempDir()
	put(t, dir, "notes.md", "sunlight")
	l := library(t, dir)
	var wg sync.WaitGroup
	for range 8 {
		wg.Add(1)
		go func() {
			defer wg.Done()
			if hits, err := l.Search(t.Context(), "sunlight"); err != nil || len(hits) != 1 {
				t.Error("invalid result", hits, err)
			}
		}()
	}
	wg.Wait()
}

func BenchmarkLibrary(b *testing.B) {
	for _, tc := range []struct{ files, size int }{{8, 4096}, {64, 32768}} {
		b.Run(fmt.Sprintf("%dx%dKiB", tc.files, tc.size/1024), func(b *testing.B) {
			dir := b.TempDir()
			seed := "本地研究资料。番茄需要充足的阳光。 A tomato needs stable lighting and water.\n"
			body := strings.Repeat(seed, tc.size/len(seed))
			for i := range tc.files {
				put(b, dir, fmt.Sprintf("doc%d.md", i), body)
			}
			l := library(b, dir)
			b.SetBytes(int64(tc.files * len(body)))
			b.ReportAllocs()
			for b.Loop() {
				hits, err := l.Search(b.Context(), "番茄需要多少阳光 tomato lighting")
				if err != nil || len(hits) != 3 {
					b.Fatal("search failed", err)
				}
			}
		})
	}
}
