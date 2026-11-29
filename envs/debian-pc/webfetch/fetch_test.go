package main

import (
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"testing"
)

func TestIsPublic(t *testing.T) {
	for _, addr := range []string{"93.184.215.14", "2606:2800:21f:cb07:6820:80da:af6b:8b2c"} {
		if !isPublic(netip.MustParseAddr(addr)) {
			t.Errorf("%s: got false", addr)
		}
	}
	for _, addr := range []string{
		"127.0.0.1", "127.1.2.3", "::1", "::ffff:127.0.0.1", "0.0.0.0", "::",
		"10.0.0.1", "172.16.0.1", "192.168.1.1", "::ffff:192.168.1.1", "fd7a:115c:a1e0::1",
		"100.64.0.1", "100.100.100.100", "100.127.255.254", "::ffff:100.101.102.103",
		"169.254.169.254", "fe80::1", "224.0.0.1", "ff02::1", "255.255.255.255",
	} {
		if isPublic(netip.MustParseAddr(addr)) {
			t.Errorf("%s: got true", addr)
		}
	}
}

// PC の中（127.0.0.1）には接続しない。リダイレクトで向けられても同じ
func TestRefusesLoopback(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		t.Errorf("connected: %s", r.URL)
	}))
	defer srv.Close()
	for _, u := range []string{srv.URL, strings.Replace(srv.URL, "127.0.0.1", "localhost", 1)} {
		if _, err := fetch(newClient(isPublic), u, 0); err == nil || !strings.Contains(err.Error(), "not a public address") {
			t.Errorf("%s: got %v", u, err)
		}
	}

	// 接続を許した 127.0.0.1 から、許さない 127.0.0.2 にリダイレクトする
	redirect := httptest.NewServer(http.RedirectHandler("http://127.0.0.2:1/", http.StatusFound))
	defer redirect.Close()
	c := newClient(func(a netip.Addr) bool { return a == netip.MustParseAddr("127.0.0.1") })
	if _, err := fetch(c, redirect.URL, 0); err == nil || !strings.Contains(err.Error(), "refusing to connect to 127.0.0.2") {
		t.Errorf("redirect: got %v", err)
	}
}

// localClient は、テスト用のサーバー（127.0.0.1）にだけ接続する
func localClient() *http.Client {
	return newClient(func(a netip.Addr) bool { return a.IsLoopback() })
}

func TestFetch(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/page":
			if !strings.HasPrefix(r.Header.Get("Accept"), "text/markdown") || r.Header.Get("User-Agent") != userAgent {
				t.Errorf("headers: %v", r.Header)
			}
			w.Header().Set("Content-Type", "text/html; charset=utf-8")
			fmt.Fprint(w, `<p>hello <a href="/next">next</a></p>`)
		case "/md":
			w.Header().Set("Content-Type", "text/markdown")
			fmt.Fprint(w, "# Title\n\n<b>kept</b>")
		case "/long":
			w.Header().Set("Content-Type", "text/plain")
			fmt.Fprint(w, strings.Repeat("あ", maxChars)+"いう")
		case "/sjis":
			w.Header().Set("Content-Type", "text/plain; charset=Shift_JIS")
			fmt.Fprint(w, "\x93\xfa\x96\x7b\x8c\xea") // 日本語
		case "/eucjp":
			w.Header().Set("Content-Type", "text/html")
			fmt.Fprint(w, `<meta charset="EUC-JP"><p>`+"\xc6\xfc\xcb\xdc\xb8\xec</p>") // 日本語
		case "/utf8":
			w.Header().Set("Content-Type", "text/markdown")
			fmt.Fprint(w, strings.Repeat("a", 1024)+"日本語")
		case "/full":
			w.Header().Set("Content-Type", "text/plain")
			fmt.Fprint(w, strings.Repeat("a", maxBody))
		case "/large":
			w.Header().Set("Content-Type", "text/plain")
			fmt.Fprint(w, strings.Repeat("a", maxBody+1))
		case "/image":
			w.Header().Set("Content-Type", "image/png")
		case "/redirect":
			http.Redirect(w, r, "/md", http.StatusFound)
		default:
			http.NotFound(w, r)
		}
	}))
	defer srv.Close()

	tests := []struct {
		path   string
		offset int
		want   string
	}{
		{"/page", 0, "URL: " + srv.URL + "/page\nStatus: 200 OK\n\nhello [next](" + srv.URL + "/next)"},
		{"/md", 0, "Status: 200 OK\n\n# Title\n\n<b>kept</b>"},
		{"/redirect", 0, "URL: " + srv.URL + "/md\n"},
		{"/missing", 0, "Status: 404 Not Found\n\n404 page not found"},
		{"/long", 0, "Showing characters 0-20000 of 20002. Call again with offset=20000 to read more.\n\nあ"},
		{"/long", 20000, "Status: 200 OK\n\nいう"},
		{"/sjis", 0, "\n\n日本語"},
		{"/eucjp", 0, "\n\n日本語"},
		{"/utf8", 0, "a日本語"},
		{"/large", 0, "Status: 200 OK\nThe page is larger than 4194304 bytes; only the beginning was read.\nShowing characters 0-20000 of 4194304."},
	}
	for _, tt := range tests {
		got, err := fetch(localClient(), srv.URL+tt.path, tt.offset)
		if err != nil || !strings.Contains(got, tt.want) {
			t.Errorf("%s (offset %d): got %q, %v, want containing %q", tt.path, tt.offset, got, err, tt.want)
		}
	}
	if got, err := fetch(localClient(), srv.URL+"/full", 0); err != nil || strings.Contains(got, "larger than") {
		t.Errorf("/full: got %.100q, %v", got, err)
	}
	if _, err := fetch(localClient(), srv.URL+"/image", 0); err == nil || !strings.Contains(err.Error(), "unsupported content type") {
		t.Errorf("/image: got %v", err)
	}
	if _, err := fetch(localClient(), "file:///etc/passwd", 0); err == nil {
		t.Error("file: no error")
	}
}

func TestDecode(t *testing.T) {
	long := strings.Repeat("a", 1024)
	tests := []struct {
		name, body, contentType string
		truncated               bool
		want                    string
	}{
		{"UTF-8 without charset", long + "日本語", "text/plain", false, long + "日本語"},
		{"UTF-8 cut in the middle of a character", long + "日本\xe8\xaa", "application/json", true, long + "日本\xe8\xaa"},
		{"charset in Content-Type", "\x93\xfa\x96\x7b\x8c\xea", "text/plain; charset=Shift_JIS", false, "日本語"},
		{"BOM", "\xef\xbb\xbf日本語", "text/plain; charset=Shift_JIS", false, "日本語"},
		{"meta", `<meta charset="EUC-JP">` + "\xc6\xfc\xcb\xdc\xb8\xec", "text/html", false, `<meta charset="EUC-JP">日本語`},
		{"not UTF-8 without charset", "caf\xe9", "text/plain", false, "café"},
	}
	for _, tt := range tests {
		got, err := decode([]byte(tt.body), tt.contentType, tt.truncated)
		if err != nil || got != tt.want {
			t.Errorf("%s: got %q, %v, want %q", tt.name, got, err, tt.want)
		}
	}
}
