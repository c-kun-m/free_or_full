package research

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/netip"
	"strings"
	"testing"
)

type transportFunc func(*http.Request) (*http.Response, error)

func (f transportFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func webFixture(t *testing.T, provider string, f transportFunc) (*Web, *Registry) {
	t.Helper()
	web, err := NewWeb(provider)
	if err != nil {
		t.Fatal(err)
	}
	web.client.Transport = f
	registry, err := Register(web)
	if err != nil {
		t.Fatal(err)
	}
	return web, registry
}
func reply(status int, data string) *http.Response {
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"application/json; charset=utf-8"}}, Body: io.NopCloser(strings.NewReader(data))}
}
func TestWikiReadAndQuery(t *testing.T) {
	calls := 0
	web, r := webFixture(t, "wikipedia-zh", func(req *http.Request) (*http.Response, error) {
		calls++
		if req.URL.Scheme != "https" || req.Host != "zh.wikipedia.org" || req.URL.Path != "/w/api.php" || len(req.Header) != 3 {
			t.Error(req.URL, req.Header)
		}
		q := req.URL.Query()
		if q.Get("explaintext") != "1" || q.Get("exlimit") != "3" {
			t.Error(q)
		}
		if calls == 1 && (q.Get("gsrsearch") != "红茶 & 产地" || q.Get("titles") != "") || calls == 2 && (q.Get("titles") != "红茶" || q.Get("generator") != "") {
			t.Error(q)
		}
		return reply(200, `{"query":{"pages":[{"pageid":12,"index":2,"title":"茶","extract":"资料"},{"pageid":13,"index":1,"title":"红茶","extract":"红茶是<b>发酵茶</b>。"},{"pageid":14,"missing":true}]}}`), nil
	})
	if _, err := Register(web, web); err != ErrDenied {
		t.Fatal("duplicate", err)
	}
	spec := r.Specs()[0]
	for _, q := range []string{"红茶 & 产地", "https://zh.wikipedia.org/wiki/红茶"} {
		report, err := r.Call(t.Context(), "web", spec.Target, q)
		if err != nil || len(report.Sources) != 2 || report.Sources[0].Excerpt != "红茶是发酵茶。" || report.Sources[0].URL != "https://zh.wikipedia.org/?curid=13" {
			t.Fatal(report, err)
		}
	}
	for _, q := range []string{"", "https://localhost/", "http://en.wikipedia.org/wiki/No", "a@example.com", "/Users/private/records", "138 0000 0000", "https://zh.wikipedia.org/wiki/A?secret=foo", "红茶\u202e", "https://127.0.0.1", "https://zh.wikipedia.org/wiki/A%7CB", "https://zh.wikipedia.org.evil.org/wiki/Tea", "https://zh.wikipedia.org/wiki/Special:all", "https://example.com/", strings.Repeat("茶", 241)} {
		if err := r.Validate("web", spec.Target, q); err == nil {
			t.Fatalf("leaked %q", q)
		}
	}
	if err := r.Validate("web", "web/wikipedia-en", "demo"); err != ErrDenied {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(t.Context())
	cancel()
	if _, err := r.Call(ctx, "web", spec.Target, "demo"); !errors.Is(err, context.Canceled) {
		t.Fatal(err)
	}
	if calls != 2 {
		t.Fatal(calls)
	}
}
func TestSearchNotAnArbitraryFetcher(t *testing.T) {
	calls := 0
	_, r := webFixture(t, "searxng:search.example.org", func(req *http.Request) (*http.Response, error) {
		calls++
		if req.URL.Path != "/search" || req.URL.Query().Get("q") != "architecture" || req.URL.Host != "search.example.org" {
			t.Fatal(req.URL)
		}
		return reply(200, `{"results":[
            {"url":"https://127.0.0.1/","title":"private","content":"x"},
            {"url":"javascript:hi","title":"bad","content":"x"},
            {"url":"https://othersite.example.org/a","title":"ok","content":"<b>keep</b>  this"},
            {"url":"https://othersite.example.org/a","title":"duplicate","content":"x"},
            {"url":"https://user:pass@other.example.org/", "title":"account","content":"x"}]}`), nil
	})
	got, err := r.Call(t.Context(), "web", "web/searxng:search.example.org", "architecture")
	if err != nil || calls != 1 || len(got.Sources) != 1 || got.Sources[0].Excerpt != "keep this" {
		t.Fatal(got, err, calls)
	}
	for _, provider := range []string{"searxng:127.0.0.1", "searxng:a.local", "foo", "searxng:http://some.net", "searxng:a.co:443"} {
		if _, err := NewWeb(provider); err == nil {
			t.Fatal(provider)
		}
	}
	for _, addr := range []string{"::1", "::ffff:10.1.1.1", "192.168.2.1", "0.0.0.0", "169.254.169.254", "fe80::123", "100.88.1.1", "2001:db8::2", "fd00::12", "192.0.2.12", "64:ff9b::0102:0304"} {
		if internetIP(netip.MustParseAddr(addr)) {
			t.Fatal(addr)
		}
	}
	if !internetIP(netip.MustParseAddr("1.1.1.1")) || !internetIP(netip.MustParseAddr("2606:4700:4700::1111")) {
		t.Fatal("public address refused")
	}
	if _, e := publicDial("example.org")(t.Context(), "tcp", "x.example.org:443"); e != ErrDenied {
		t.Fatal(e)
	}
}
func TestWebFailClosed(t *testing.T) {
	cases := []struct {
		r    *http.Response
		want error
	}{
		{reply(200, "[]"), ErrUnavailable}, {reply(200, `{"error":{"code":"blocked"}}`), ErrUnavailable},
		{reply(200, "{}"), ErrNoEvidence}, {reply(429, "{}"), ErrUnavailable}, {reply(200, strings.Repeat("x", webMaxBytes+2)), ErrLimit},
	}
	moved := reply(302, "discard")
	moved.Header.Set("Location", "https://other.example.com")
	cases = append(cases, struct {
		r    *http.Response
		want error
	}{moved, ErrUnavailable})
	for _, c := range cases {
		calls := 0
		_, r := webFixture(t, "wikipedia-en", func(*http.Request) (*http.Response, error) { calls++; return c.r, nil })
		if _, err := r.Call(t.Context(), "web", "web/wikipedia-en", "tea"); err != c.want || calls != 1 {
			t.Fatal(c.want, err, calls)
		}
	}
}
