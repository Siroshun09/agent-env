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
	mux := http.NewServeMux()
	// handle は、path に contentType の body を返すページを置く
	handle := func(path, contentType, body string) {
		mux.HandleFunc(path, func(w http.ResponseWriter, _ *http.Request) {
			w.Header().Set("Content-Type", contentType)
			fmt.Fprint(w, body)
		})
	}
	handle("/page", "text/html; charset=utf-8", `<p>hello <a href="/next">next</a></p>`)
	handle("/md", "text/markdown", "# Title\n\n<b>kept</b>")
	handle("/sjis", "text/plain; charset=Shift_JIS", "\x93\xfa\x96\x7b\x8c\xea") // 日本語
	handle("/long", "text/plain", strings.Repeat("あ", maxChars)+"いう")
	handle("/full", "text/plain", strings.Repeat("a", maxBody))
	handle("/large", "text/plain", strings.Repeat("a", maxBody-1)+"日") // 上限は「日」の途中
	handle("/image", "image/png", "")
	mux.Handle("/redirect", http.RedirectHandler("/md", http.StatusFound))
	mux.HandleFunc("/headers", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		fmt.Fprintf(w, "%s | %s", r.Header.Get("Accept"), r.Header.Get("User-Agent"))
	})
	srv := httptest.NewServer(mux)
	defer srv.Close()

	tests := []struct {
		path   string
		offset int
		want   string
	}{
		{"/page", 0, "URL: " + srv.URL + "/page\nStatus: 200 OK\n\nhello [next](" + srv.URL + "/next)"},
		{"/md", 0, "Status: 200 OK\n\n# Title\n\n<b>kept</b>"},
		{"/sjis", 0, "\n\n日本語"},
		{"/redirect", 0, "URL: " + srv.URL + "/md\n"},
		{"/missing", 0, "Status: 404 Not Found\n\n404 page not found"},
		{"/headers", 0, "\n\ntext/markdown, text/html;q=0.9, text/plain;q=0.8 | " + userAgent},
		{"/long", 0, "Showing characters 0-20000 of 20002. Call again with offset=20000 to read more.\n\nあ"},
		{"/long", 20000, "Status: 200 OK\n\nいう"},
		{"/full", 0, "Status: 200 OK\nShowing characters 0-20000 of 4194304."},
		{"/large", 0, "Status: 200 OK\nThe page is larger than 4194304 bytes; only the beginning was read.\nShowing characters 0-20000 of 4194303."},
	}
	for _, tt := range tests {
		t.Run(fmt.Sprintf("%s@%d", tt.path, tt.offset), func(t *testing.T) {
			if got, err := fetch(localClient(), srv.URL+tt.path, tt.offset); err != nil || !strings.Contains(got, tt.want) {
				t.Errorf("got %.300q, %v, want containing %q", got, err, tt.want)
			}
		})
	}

	errTests := []struct{ url, want string }{
		{srv.URL + "/image", `unsupported content type "image/png"`},
		{"file:///etc/passwd", `unsupported protocol scheme "file"`},
	}
	for _, tt := range errTests {
		if _, err := fetch(localClient(), tt.url, 0); err == nil || !strings.Contains(err.Error(), tt.want) {
			t.Errorf("%s: got %v, want %q", tt.url, err, tt.want)
		}
	}
}

func TestTrimPartialRune(t *testing.T) {
	tests := []struct{ in, want string }{
		{"", ""},
		{"ab", "ab"},
		{"a日", "a日"},
		{"a\xe6\x97", "a"}, // 「日」の途中
		{"a\xf0\x9f", "a"}, // 4 バイトの文字の途中
		{"a\x97", "a\x97"}, // 文字の先頭が無いものは残す（decode が扱う）
	}
	for _, tt := range tests {
		if got := string(trimPartialRune([]byte(tt.in))); got != tt.want {
			t.Errorf("%q: got %q, want %q", tt.in, got, tt.want)
		}
	}
}

func TestDecode(t *testing.T) {
	ascii := strings.Repeat("a", 1024) // DetermineEncoding が見る範囲
	tests := []struct{ name, body, contentType, want string }{
		{"UTF-8 without charset", ascii + "日本語", "text/plain", ascii + "日本語"},
		{"charset in Content-Type", "\x93\xfa\x96\x7b\x8c\xea", "text/plain; charset=Shift_JIS", "日本語"},
		{"BOM over Content-Type", "\xef\xbb\xbf日本語", "text/plain; charset=Shift_JIS", "日本語"},
		{"meta", `<meta charset="EUC-JP">` + "\xc6\xfc\xcb\xdc\xb8\xec", "text/html", `<meta charset="EUC-JP">日本語`},
		{"not UTF-8 without charset", "caf\xe9", "text/plain", "café"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if got, err := decode([]byte(tt.body), tt.contentType); err != nil || got != tt.want {
				t.Errorf("got %q, %v, want %q", got, err, tt.want)
			}
		})
	}
}
