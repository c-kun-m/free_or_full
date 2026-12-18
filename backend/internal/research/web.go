package research

import (
	"cmp"
	"context"
	"crypto/tls"
	"encoding/json"
	"html"
	"io"
	"mime"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode"

	"phoneassistant/internal/goals"
	"phoneassistant/internal/memory"
)

const webMaxBytes = 512 << 10

var domainRE = regexp.MustCompile(`^([a-z0-9][a-z0-9-]{0,62}\.)+[a-z]{2,24}$`)
var tags = regexp.MustCompile(`<[^<>]{1,300}>`)

type Web struct {
	provider, host string
	client         *http.Client
}
type wikiPage struct {
	ID             int64 `json:"pageid"`
	Index          int   `json:"index"`
	Title, Extract string
	Missing        bool
}
type webResponse struct {
	Error *struct{ Code string } `json:"error"`
	Query struct {
		Pages []wikiPage `json:"pages"`
	} `json:"query"`
	Results []struct{ Title, Content, URL string } `json:"results"`
}

func wikiHost(provider string) string {
	switch provider {
	case "wikipedia-zh":
		return "zh.wikipedia.org"
	case "wikipedia-en":
		return "en.wikipedia.org"
	}
	return ""
}

func publicDomain(host string) bool {
	if len(host) > 220 || !domainRE.MatchString(host) {
		return false
	}
	for _, suffix := range []string{".localhost", ".local", ".home.arpa", ".lan", ".internal", ".onion", ".localdomain", ".invalid", ".test"} {
		if strings.HasSuffix(host, suffix) {
			return false
		}
	}
	return true
}
func safeLink(s string) bool {
	if len(s) > 1024 || strings.ContainsAny(s, "\\\r\n\t") || memory.Sensitive(s) {
		return false
	}
	u, err := url.Parse(s)
	if err != nil || u.Scheme != "https" || u.Opaque != "" || u.User != nil || u.Host != u.Hostname() || !publicDomain(u.Hostname()) {
		return false
	}
	if t, e := url.QueryUnescape(s); e != nil || memory.Sensitive(t) || strings.ContainsFunc(t, func(r rune) bool { return unicode.IsControl(r) || unicode.In(r, unicode.Bidi_Control) }) {
		return false
	}
	return true
}

func wikiTitle(provider, s string) string {
	host := wikiHost(provider)
	if host == "" || !safeLink(s) {
		return ""
	}
	u, _ := url.Parse(s)
	if u.Host != host || u.RawQuery != "" || u.Fragment != "" || !strings.HasPrefix(u.Path, "/wiki/") {
		return ""
	}
	name := strings.TrimPrefix(u.Path, "/wiki/")
	if strings.ContainsAny(name, "|:#?\\") || strings.Contains(name, "..") {
		return ""
	}
	return name
}

var reservedBlocks = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"), netip.MustParsePrefix("100.64.0.0/10"), netip.MustParsePrefix("192.0.0.0/24"),
	netip.MustParsePrefix("192.0.2.0/24"), netip.MustParsePrefix("192.88.99.0/24"), netip.MustParsePrefix("198.18.0.0/15"),
	netip.MustParsePrefix("198.51.100.0/24"), netip.MustParsePrefix("203.0.113.0/24"), netip.MustParsePrefix("240.0.0.0/4"),
	netip.MustParsePrefix("2001::/23"), netip.MustParsePrefix("2001:db8::/32"), netip.MustParsePrefix("2002::/16"),
	netip.MustParsePrefix("3fff::/20"),
}

func internetIP(ip netip.Addr) bool {
	ip = ip.Unmap()
	if !ip.IsGlobalUnicast() || ip.IsPrivate() || ip.Zone() != "" ||
		ip.Is6() && !netip.MustParsePrefix("2000::/3").Contains(ip) {
		return false
	}
	for _, p := range reservedBlocks {
		if p.Contains(ip) {
			return false
		}
	}
	return true
}

// Resolve once, vet the exact address and dial by IP. HTTPS still verifies
// the configured hostname. No proxy environment, redirects, or URL fetches
// based on strings in retrieved documents.
func publicDial(host string) func(context.Context, string, string) (net.Conn, error) {
	return func(ctx context.Context, network, address string) (net.Conn, error) {
		if address != net.JoinHostPort(host, "443") || network != "tcp" {
			return nil, ErrDenied
		}
		ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", host)
		if err != nil {
			return nil, ErrUnavailable
		}
		for _, ip := range ips {
			if !internetIP(ip) {
				return nil, ErrDenied
			}
		}
		dialer := net.Dialer{Timeout: 3 * time.Second}
		for _, ip := range ips[:min(len(ips), 4)] {
			if ctx.Err() != nil {
				return nil, ctx.Err()
			}
			c, err := dialer.DialContext(ctx, "tcp", net.JoinHostPort(ip.String(), "443"))
			if err == nil {
				return c, nil
			}
		}
		return nil, ErrUnavailable
	}
}

func NewWeb(provider string) (*Web, error) {
	host := wikiHost(provider)
	if strings.HasPrefix(provider, "searxng:") {
		host = strings.TrimPrefix(provider, "searxng:")
	}
	if !publicDomain(host) {
		return nil, ErrDenied
	}
	transport := &http.Transport{
		DialContext: publicDial(host), TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
		DisableKeepAlives: true, DisableCompression: true, TLSHandshakeTimeout: 5 * time.Second,
		MaxResponseHeaderBytes: 32 << 10, ResponseHeaderTimeout: 8 * time.Second,
	}
	return &Web{provider: provider, host: host, client: &http.Client{Transport: transport, Timeout: 15 * time.Second,
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}}, nil
}
func (w *Web) Describe() Spec {
	return Spec{ID: "web", Target: "web/" + w.provider, Seconds: 15, MaxRunes: 240, Network: true}
}

func (w *Web) request(ctx context.Context, q string) (*http.Request, error) {
	dest := url.URL{Scheme: "https", Host: w.host}
	params := url.Values{}
	if wikiHost(w.provider) != "" {
		dest.Path = "/w/api.php"
		params = url.Values{"action": {"query"}, "format": {"json"}, "formatversion": {"2"},
			"prop": {"extracts"}, "exintro": {"1"}, "explaintext": {"1"}, "exchars": {"480"}, "exlimit": {"3"}}
		if title := wikiTitle(w.provider, q); title != "" {
			params.Set("titles", title)
			params.Set("redirects", "1")
		} else {
			params.Set("generator", "search")
			params.Set("gsrsearch", q)
			params.Set("gsrlimit", "3")
			params.Set("gsrnamespace", "0")
		}
	} else {
		dest.Path = "/search"
		params = url.Values{"format": {"json"}, "q": {q}, "safesearch": {"2"}, "categories": {"general"}}
	}
	dest.RawQuery = params.Encode()
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, dest.String(), nil)
	if err != nil {
		return nil, ErrDenied
	}
	req.Header.Set("User-Agent", "PhoneAssistant/0.5 (https://github.com/c-kun-m/free_or_full)")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Accept-Encoding", "identity")
	return req, nil
}

func excerpt(s string, n int) string {
	s = html.UnescapeString(tags.ReplaceAllString(s, ""))
	clean := strings.Join(strings.Fields(s), " ")
	r := []rune(clean)
	if len(r) > n {
		return string(r[:n-1]) + "…"
	}
	return clean
}

func (w *Web) Execute(ctx context.Context, question string) (Report, error) {
	req, err := w.request(ctx, question)
	if err != nil {
		return Report{}, err
	}
	resp, err := w.client.Do(req)
	if err != nil {
		return Report{}, ErrUnavailable
	}
	defer resp.Body.Close()
	typ, _, _ := mime.ParseMediaType(resp.Header.Get("Content-Type"))
	if resp.StatusCode != 200 || typ != "application/json" || resp.ContentLength > webMaxBytes {
		return Report{}, ErrUnavailable
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, webMaxBytes+1))
	if err != nil || len(body) > webMaxBytes {
		return Report{}, ErrLimit
	}
	var raw webResponse
	if json.Unmarshal(body, &raw) != nil || raw.Error != nil {
		return Report{}, ErrUnavailable
	}
	var out Report
	seen := map[string]bool{}
	add := func(title, link, snippet string) {
		if len(out.Sources) >= maxHits || !safeLink(link) || seen[link] {
			return
		}
		title = excerpt(title, 200)
		snippet = excerpt(snippet, 600)
		if !plain(title, 200) || !plain(snippet, 600) {
			return
		}
		seen[link] = true
		out.Sources = append(out.Sources, goals.Reference{Title: title, URL: link, Excerpt: snippet})
	}
	if wikiHost(w.provider) != "" {
		slices.SortStableFunc(raw.Query.Pages, func(a, b wikiPage) int { return cmp.Compare(a.Index, b.Index) })
		for _, page := range raw.Query.Pages {
			if !page.Missing && page.ID > 0 {
				add(page.Title, "https://"+w.host+"/?curid="+strconv.FormatInt(page.ID, 10), page.Extract)
			}
		}
		out.Text = "维基百科条目导言，按搜索匹配顺序列出。摘录来自对应条目及其贡献者，遵循 CC BY-SA 条款，内容尚未交叉核实。"
	} else {
		for _, item := range raw.Results {
			add(item.Title, item.URL, item.Content)
		}
		out.Text = "检索到公开网页。以下为搜索服务返回的摘要，尚未核实原文。"
	}
	if len(out.Sources) == 0 {
		return Report{}, ErrNoEvidence
	}
	return out, nil
}
