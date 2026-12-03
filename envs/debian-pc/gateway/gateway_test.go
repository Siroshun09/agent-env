package main

import (
	"bufio"
	"encoding/base64"
	"fmt"
	"io"
	"maps"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"
)

// テストで使う tailnet の設定
const (
	tailnetHost     = "agent-box.example.ts.net"
	tailnetPassword = "secret"
)

// basic は Basic 認証の Authorization ヘッダーを返す
func basic(user, password string) map[string]string {
	return map[string]string{"Authorization": "Basic " + base64.StdEncoding.EncodeToString([]byte(user+":"+password))}
}

// isTailnet は、host が tailnet のホスト名なら true を返す（テーブルのテストで、送る入口を選ぶ）
func isTailnet(host string) bool {
	return strings.Contains(host, ".ts.net")
}

// withSession は、header にセッションの Cookie を加えて返す
func withSession(token string, header map[string]string) map[string]string {
	h := map[string]string{"Cookie": sessionCookie + "=" + token}
	for k, v := range header {
		h[k] = v
	}
	return h
}

// login は、tailnet の入口のログイン画面に、ユーザー名とパスワードを送る
func login(t *testing.T, gw *httptest.Server, user, password string, header map[string]string) *http.Response {
	t.Helper()
	form := url.Values{"user": {user}, "password": {password}}
	header = maps.Clone(header)
	if header == nil {
		header = map[string]string{}
	}
	header["Content-Type"] = "application/x-www-form-urlencoded"
	res, _ := do(t, gw, "POST", tailnetHost, loginPath, strings.NewReader(form.Encode()), header)
	return res
}

// newSession は、tailnet の入口にログインし、セッションの Cookie の値を返す
func newSession(t *testing.T, gw *httptest.Server) string {
	t.Helper()
	for _, c := range login(t, gw, "agent", tailnetPassword, nil).Cookies() {
		if c.Name == sessionCookie {
			return c.Value
		}
	}
	t.Fatal("ログインできません")
	return ""
}

// startUpstream は handler で応答するサーバーを立て、その URL を返す
func startUpstream(t *testing.T, handler http.HandlerFunc) *url.URL {
	t.Helper()
	s := httptest.NewServer(handler)
	t.Cleanup(s.Close)
	u, err := url.Parse(s.URL)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

// echo は、受けたリクエストの内容を返し、CORS を許可する上流
func echo(name string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Access-Control-Allow-Origin", "*")
		fmt.Fprintf(w, "%s host=%s path=%s query=%s cookie=%s auth=%s xff=%s origin=%s",
			name, r.Host, r.URL.Path, r.URL.RawQuery, r.Header.Get("Cookie"), r.Header.Get("Authorization"), r.Header.Get("X-Forwarded-For"), r.Header.Get("Origin"))
	}
}

// testUpstreams は、すべての振り分け先を up にする。up が nil なら、名前を返す echo にする
func testUpstreams(t *testing.T, up *url.URL) upstreams {
	t.Helper()
	if up != nil {
		return upstreams{term: up, view: up, llm: up, metrics: up, logs: up}
	}
	return upstreams{
		term:    startUpstream(t, echo("term")),
		view:    startUpstream(t, echo("view")),
		llm:     startUpstream(t, echo("llm")),
		metrics: startUpstream(t, echo("metrics")),
		logs:    startUpstream(t, echo("logs")),
	}
}

// startGateway は、SSH の転送の入口を立てる
func startGateway(t *testing.T, up *url.URL) *httptest.Server {
	t.Helper()
	gw := httptest.NewServer(newHandler(testUpstreams(t, up), newMetrics()))
	t.Cleanup(gw.Close)
	return gw
}

// startTailnetGateway は、tailnet の入口を立てる
func startTailnetGateway(t *testing.T, up *url.URL, password string) *httptest.Server {
	t.Helper()
	gw := httptest.NewServer(newTailnetHandler(testUpstreams(t, up), tailnetHost, password, newMetrics()))
	t.Cleanup(gw.Close)
	return gw
}

func get(t *testing.T, gw *httptest.Server, method, host, path string, header map[string]string) (*http.Response, string) {
	t.Helper()
	return do(t, gw, method, host, path, nil, header)
}

// do はリクエストを送り、応答と本文を返す。リダイレクトはたどらない
func do(t *testing.T, gw *httptest.Server, method, host, path string, body io.Reader, header map[string]string) (*http.Response, string) {
	t.Helper()
	req, err := http.NewRequest(method, gw.URL+path, body)
	if err != nil {
		t.Fatal(err)
	}
	req.Host = host
	for k, v := range header {
		req.Header.Set(k, v)
	}
	client := *gw.Client()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	res, err := client.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()
	b, err := io.ReadAll(res.Body)
	if err != nil {
		t.Fatal(err)
	}
	return res, string(b)
}

func TestRouting(t *testing.T) {
	local, tn := startGateway(t, nil), startTailnetGateway(t, nil, tailnetPassword)
	token := newSession(t, tn)
	tests := []struct {
		method, host, path string
		wantCode           int
		wantBody           string
	}{
		{"GET", "agent-box.localhost:8700", "/", 200, "<title>agent-box</title>"},
		{"GET", "AGENT-BOX.LOCALHOST:8700", "/", 200, "<title>agent-box</title>"},
		{"GET", "agent-box.localhost", "/", 200, "<title>agent-box</title>"},
		{"GET", "agent-box.localhost:8700", "/other", 404, ""},
		{"GET", "term.agent-box.localhost:8700", "/ws?x=1", 200, "term host=term.agent-box.localhost:8700 path=/ws query=x=1"},
		// 端末の内容を読むだけのページ（/view/ の下だけ）
		{"GET", "term.agent-box.localhost:8700", "/view/3", 200, "view host=term.agent-box.localhost:8700 path=/view/3"},
		{"GET", "term.agent-box.localhost:8700", "/view", 307, `href="/view/"`},
		{"GET", "term.agent-box.localhost:8700", "/viewer", 200, "term host=term.agent-box.localhost:8700 path=/viewer"},
		{"GET", "llm.agent-box.localhost:8700", "/v1/models", 200, "llm host=127.0.0.1:"}, // TestLLMHost
		{"GET", "metrics.agent-box.localhost:8700", "/vmui/", 200, "metrics host=metrics.agent-box.localhost:8700 path=/vmui/"},
		{"GET", "logs.agent-box.localhost:8700", "/select/vmui/", 200, "logs host=logs.agent-box.localhost:8700 path=/select/vmui/"},
		{"GET", "dash.agent-box.localhost:8700", "/", 200, "<title>監視の概要</title>"},
		{"GET", "dash.agent-box.localhost:8700", "/api/v1/query?query=up", 200, "metrics host=dash.agent-box.localhost:8700 path=/api/v1/query query=query=up"},
		{"GET", "dash.agent-box.localhost:8700", "/api/v1/query_range?query=up", 200, "metrics host=dash.agent-box.localhost:8700 path=/api/v1/query_range"},
		// 概要ページからは、問い合わせと集計（読み取り）以外の API は使えない
		{"POST", "dash.agent-box.localhost:8700", "/api/v1/query", 405, ""},
		{"GET", "dash.agent-box.localhost:8700", "/api/v1/admin/tsdb/delete_series", 404, ""},
		{"GET", "dash.agent-box.localhost:8700", "/api/v1/import", 404, ""},
		{"GET", "dash.agent-box.localhost:8700", "/select/logsql/stats_query_range?query=x", 200, "logs host=dash.agent-box.localhost:8700 path=/select/logsql/stats_query_range query=query=x"},
		{"POST", "dash.agent-box.localhost:8700", "/select/logsql/stats_query_range", 405, ""},
		{"GET", "dash.agent-box.localhost:8700", "/select/logsql/query?query=*", 404, ""},
		{"GET", "dash.agent-box.localhost:8700", "/delete/run_task", 404, ""},
		// 知らないホスト名（DNS リバインディング）と IP アドレス
		{"GET", "evil.example:8700", "/", 421, ""},
		{"GET", "term.agent-box.localhost.evil.example:8700", "/", 421, ""},
		{"GET", "127.0.0.1:8700", "/", 421, ""},
		{"GET", "", "/", 421, ""},
		// tailnet の入口（tailscale serve から、ログイン済み）。画面はポートで選ぶ
		{"GET", "agent-box.example.ts.net", "/", 200, "<title>agent-box</title>"},
		{"GET", "AGENT-BOX.example.ts.net:443", "/", 200, "<title>agent-box</title>"},
		{"GET", "agent-box.example.ts.net:8443", "/ws", 200, "term host=agent-box.example.ts.net:8443 path=/ws"},
		{"GET", "agent-box.example.ts.net:8443", "/view/", 200, "view host=agent-box.example.ts.net:8443 path=/view/"},
		{"GET", "agent-box.example.ts.net:8444", "/", 200, "<title>監視の概要</title>"},
		{"GET", "agent-box.example.ts.net:8445", "/v1/models", 200, "llm host=127.0.0.1:"},
		{"GET", "agent-box.example.ts.net:8446", "/vmui/", 200, "metrics host=agent-box.example.ts.net:8446"},
		{"GET", "agent-box.example.ts.net:8447", "/select/vmui/", 200, "logs host=agent-box.example.ts.net:8447"},
		{"GET", "agent-box.example.ts.net:9999", "/", 421, ""},
		{"GET", "other.example.ts.net", "/", 421, ""},
		{"GET", "term.agent-box.example.ts.net:8443", "/", 421, ""},
	}
	for _, tt := range tests {
		t.Run(tt.method+" "+tt.host+tt.path, func(t *testing.T) {
			gw, header := local, map[string]string(nil)
			if isTailnet(tt.host) {
				gw, header = tn, withSession(token, nil)
			}
			res, body := get(t, gw, tt.method, tt.host, tt.path, header)
			if res.StatusCode != tt.wantCode || !strings.Contains(body, tt.wantBody) {
				t.Errorf("got %d %q, want %d containing %q", res.StatusCode, body, tt.wantCode, tt.wantBody)
			}
		})
	}
}

func TestHeaders(t *testing.T) {
	gw := startGateway(t, nil)
	res, body := get(t, gw, "GET", "term.agent-box.localhost:8700", "/", map[string]string{
		"Authorization":   "Basic YWdlbnQ6eA==",
		"X-Forwarded-For": "192.0.2.1",
	})

	// 端末の Basic 認証はそのまま届き、外から来た X-Forwarded-For は届かない
	if !strings.Contains(body, "auth=Basic YWdlbnQ6eA== xff=") || !strings.Contains(body, "xff= ") {
		t.Errorf("upstream got %q", body)
	}
	// CORS の許可は消し、埋め込みは禁止する
	want := map[string]string{
		"Access-Control-Allow-Origin": "",
		"X-Frame-Options":             "DENY",
		"Content-Security-Policy":     "frame-ancestors 'none'",
	}
	for k, v := range want {
		if got := res.Header.Get(k); got != v {
			t.Errorf("%s = %q, want %q", k, got, v)
		}
	}
}

func TestCrossOrigin(t *testing.T) {
	local, tn := startGateway(t, nil), startTailnetGateway(t, nil, tailnetPassword)
	token := newSession(t, tn)
	tests := []struct {
		name               string
		method, host, path string // path は空なら /x
		header             map[string]string
		wantCode           int
	}{
		{"ブラウザ以外（curl など）", "GET", "metrics.agent-box.localhost:8700", "", nil, 200},
		{"同じオリジンの fetch", "GET", "metrics.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors", "Origin": "http://metrics.agent-box.localhost:8700"}, 200},
		{"同じオリジンからの送信", "POST", "llm.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors", "Origin": "http://llm.agent-box.localhost:8700"}, 200},
		{"同じオリジンからの送信（ポート番号なし）", "POST", "llm.agent-box.localhost", "",
			map[string]string{"Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors", "Origin": "http://llm.agent-box.localhost"}, 200},
		{"Origin にだけポート番号がある", "POST", "llm.agent-box.localhost", "", map[string]string{"Origin": "http://llm.agent-box.localhost:8700"}, 403},
		{"アドレスバーから開く", "GET", "term.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "none", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"アドレスバーから、入口のほかの URL を開く", "GET", "metrics.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "none", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"画面の中のリンク", "GET", "metrics.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"一覧のページからのリンク", "GET", "term.agent-box.localhost:8700", "/",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"一覧のページから、指標の入口へのリンク", "GET", "metrics.agent-box.localhost:8700", "/vmui/",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"ほかの画面から、入口のほかの URL への移動", "GET", "metrics.agent-box.localhost:8700", "/api/v1/admin/tsdb/delete_series",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 403},
		{"別のサイトから、入口のほかの URL への移動", "GET", "logs.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 403},
		{"別のサイトからのリンク", "GET", "llm.agent-box.localhost:8700", "/",
			map[string]string{"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"別のサイトからの fetch", "GET", "metrics.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "cors", "Origin": "https://evil.example"}, 403},
		{"別のサイトからの script 要素", "GET", "metrics.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "no-cors", "Sec-Fetch-Dest": "script"}, 403},
		{"別のサイトの iframe", "GET", "term.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "iframe"}, 403},
		{"ほかの画面（同じサイト）からの fetch", "GET", "term.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "cors", "Origin": "http://llm.agent-box.localhost:8700"}, 403},
		{"別のサイトからのフォームの送信", "POST", "llm.agent-box.localhost:8700", "",
			map[string]string{"Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document", "Origin": "https://evil.example"}, 403},
		{"Sec-Fetch-* を送らないブラウザの、別のオリジンからの送信", "POST", "llm.agent-box.localhost:8700", "",
			map[string]string{"Origin": "https://evil.example"}, 403},
		{"Origin が null", "POST", "llm.agent-box.localhost:8700", "", map[string]string{"Origin": "null"}, 403},
		{"Origin のポートが違う", "POST", "llm.agent-box.localhost:8700", "", map[string]string{"Origin": "http://llm.agent-box.localhost:9999"}, 403},
		{"tailnet: 同じオリジンからの送信", "POST", "agent-box.example.ts.net:8445", "",
			map[string]string{"Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors", "Origin": "https://agent-box.example.ts.net:8445"}, 200},
		{"tailnet: ほかの画面から一覧のページ（443）への送信", "POST", "agent-box.example.ts.net", "",
			map[string]string{"Origin": "https://agent-box.example.ts.net:8445"}, 403},
		{"tailnet: http の Origin", "POST", "agent-box.example.ts.net:8445", "", map[string]string{"Origin": "http://agent-box.example.ts.net:8445"}, 403},
		{"tailnet: ほかの画面（ポート違い）からの fetch", "GET", "agent-box.example.ts.net:8443", "",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "cors", "Origin": "https://agent-box.example.ts.net:8445"}, 403},
		{"tailnet: ほかの画面から、入口のほかの URL への移動", "GET", "agent-box.example.ts.net:8446", "/api/v1/admin/tsdb/delete_series",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 403},
		{"tailnet: 一覧のページから、ログの入口へのリンク", "GET", "agent-box.example.ts.net:8447", "/select/vmui/",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"tailnet: 一覧のページからのリンク", "GET", "agent-box.example.ts.net:8443", "/",
			map[string]string{"Sec-Fetch-Site": "same-site", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}, 200},
		{"localhost に https の Origin", "POST", "llm.agent-box.localhost:8700", "", map[string]string{"Origin": "https://llm.agent-box.localhost:8700"}, 403},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			gw, header := local, tt.header
			if isTailnet(tt.host) {
				gw, header = tn, withSession(token, tt.header)
			}
			path := tt.path
			if path == "" {
				path = "/x"
			}
			if res, body := get(t, gw, tt.method, tt.host, path, header); res.StatusCode != tt.wantCode {
				t.Errorf("got %d %q, want %d", res.StatusCode, body, tt.wantCode)
			}
		})
	}
}

// ローカル LLM には、Host を中継先にし、Origin を除いて届ける（llama-server が 127.0.0.1 宛ての同じオリジンだけを受け付けるため）。
// ほかの画面には、元の Host と Origin が届く
func TestLLMHost(t *testing.T) {
	gw := startGateway(t, nil)
	tests := []struct{ host, want string }{
		{"llm.agent-box.localhost:8700", "llm host=127.0.0.1:"},
		{"term.agent-box.localhost:8700", "term host=term.agent-box.localhost:8700 "},
	}
	for _, tt := range tests {
		origin := "http://" + tt.host
		res, body := get(t, gw, "POST", tt.host, "/v1/chat/completions", map[string]string{"Origin": origin, "Sec-Fetch-Site": "same-origin", "Sec-Fetch-Mode": "cors"})
		if res.StatusCode != 200 || !strings.Contains(body, tt.want) || !strings.Contains(body, "path=/v1/chat/completions") {
			t.Errorf("%s: got %d %q, want containing %q", tt.host, res.StatusCode, body, tt.want)
		}
		wantOrigin := "origin=" + origin
		if strings.HasPrefix(tt.host, "llm.") {
			wantOrigin = "origin="
		}
		if !strings.HasSuffix(body, wantOrigin) {
			t.Errorf("%s: got %q, want ending with %q", tt.host, body, wantOrigin)
		}
	}
}

func TestUpstreamDown(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	down := &url.URL{Scheme: "http", Host: l.Addr().String()}
	l.Close()

	gw := startGateway(t, down)
	if res, _ := get(t, gw, "GET", "llm.agent-box.localhost", "/", nil); res.StatusCode != http.StatusBadGateway {
		t.Errorf("got %d, want 502", res.StatusCode)
	}
}

// LLM の応答（SSE）は、上流が書いたそばから届く
func TestStreaming(t *testing.T) {
	release := make(chan struct{})
	up := startUpstream(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, "data: first\n\n")
		w.(http.Flusher).Flush()
		<-release
	})
	t.Cleanup(func() { close(release) }) // 上流のサーバーを閉じる前に、ハンドラーを終わらせる
	gw := startGateway(t, up)

	req, err := http.NewRequest("POST", gw.URL+"/v1/chat/completions", nil)
	if err != nil {
		t.Fatal(err)
	}
	req.Host = "llm.agent-box.localhost:8700"
	res, err := gw.Client().Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer res.Body.Close()

	line := make(chan string, 1)
	go func() {
		l, _ := bufio.NewReader(res.Body).ReadString('\n')
		line <- l
	}()
	select {
	case l := <-line:
		if l != "data: first\n" {
			t.Errorf("got %q", l)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("the first event was not flushed")
	}
}

// 端末（WebSocket）の接続を中継できる。上流には元の Host と Origin が届く
func TestWebSocket(t *testing.T) {
	up := startUpstream(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Upgrade") != "websocket" || r.Host != "term.agent-box.localhost:8700" || r.Header.Get("Origin") != "http://term.agent-box.localhost:8700" {
			http.Error(w, "bad upgrade", http.StatusBadRequest)
			return
		}
		conn, rw, err := http.NewResponseController(w).Hijack()
		if err != nil {
			return
		}
		defer conn.Close()
		fmt.Fprint(rw, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n")
		rw.Flush()
		// 受けた 1 行をそのまま返す
		l, _ := rw.ReadString('\n')
		fmt.Fprint(rw, "echo:"+l)
		rw.Flush()
	})
	gw := startGateway(t, up)

	// upgrade は、Origin を付けて WebSocket の接続を始め、応答とその後の読み書きに使う接続を返す
	upgrade := func(origin, site string) (*http.Response, *bufio.ReadWriter) {
		t.Helper()
		conn, err := net.Dial("tcp", gw.Listener.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { conn.Close() })
		if err := conn.SetDeadline(time.Now().Add(5 * time.Second)); err != nil {
			t.Fatal(err)
		}
		fmt.Fprintf(conn, "GET /ws HTTP/1.1\r\nHost: term.agent-box.localhost:8700\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"+
			"Origin: %s\r\nSec-Fetch-Site: %s\r\nSec-Fetch-Mode: websocket\r\n\r\n", origin, site)
		rw := bufio.NewReadWriter(bufio.NewReader(conn), bufio.NewWriter(conn))
		res, err := http.ReadResponse(rw.Reader, nil)
		if err != nil {
			t.Fatal(err)
		}
		return res, rw
	}

	t.Run("同じオリジン", func(t *testing.T) {
		res, rw := upgrade("http://term.agent-box.localhost:8700", "same-origin")
		if res.StatusCode != http.StatusSwitchingProtocols {
			t.Fatalf("got %d", res.StatusCode)
		}
		fmt.Fprint(rw, "hello\n")
		rw.Flush()
		if l, _ := rw.ReadString('\n'); l != "echo:hello\n" {
			t.Errorf("got %q", l)
		}
	})
	t.Run("別のサイト", func(t *testing.T) {
		if res, _ := upgrade("https://evil.example", "cross-site"); res.StatusCode != http.StatusForbidden {
			t.Errorf("got %d, want 403", res.StatusCode)
		}
	})
}

// tailnet の入口では、Host ヘッダーに関係なく、ログイン画面のほかは、どのリクエストにもログインを求める
func TestTailnetAuth(t *testing.T) {
	gw := startTailnetGateway(t, nil, tailnetPassword)
	token := newSession(t, gw)
	navigate := map[string]string{"Sec-Fetch-Site": "none", "Sec-Fetch-Mode": "navigate", "Sec-Fetch-Dest": "document"}
	tests := []struct {
		name     string
		host     string
		path     string
		header   map[string]string
		wantCode int
	}{
		{"ログインなし（一覧）", "agent-box.example.ts.net", "/", nil, 401},
		{"ログインなし（指標）", "agent-box.example.ts.net:8446", "/vmui/", nil, 401},
		{"ログインなし（画面を開く）", "agent-box.example.ts.net:8446", "/vmui/", navigate, 303},
		{"ログイン済み", "agent-box.example.ts.net:8446", "/vmui/", withSession(token, nil), 200},
		{"知らないセッション", "agent-box.example.ts.net:8446", "/vmui/", withSession("x"+token, nil), 401},
		{"Cookie の名前が違う", "agent-box.example.ts.net:8446", "/vmui/", map[string]string{"Cookie": "agent-box-session=" + token}, 401},
		// Basic 認証では開けない（端末の ttyd が確認するもので、ゲートウェイのログインではない）
		{"Basic 認証", "agent-box.example.ts.net:8446", "/vmui/", basic("agent", tailnetPassword), 401},
		// ログイン画面は、一覧のページのオリジンでだけ開ける
		{"ログイン画面", "agent-box.example.ts.net", loginPath, nil, 200},
		{"ログイン画面（443 を明示）", "agent-box.example.ts.net:443", loginPath, nil, 200},
		{"ほかのポートのログイン画面", "agent-box.example.ts.net:8446", loginPath, nil, 401},
		{"*.localhost のログイン画面", "agent-box.localhost", loginPath, nil, 401},
		// tailscale serve は Host ヘッダーを確かめずに中継するので、*.localhost や知らないホスト名でもログインを求める
		{"Host が *.localhost（ログインなし）", "metrics.agent-box.localhost:8700", "/vmui/", nil, 401},
		{"Host が *.localhost（ポートなし、ログインなし）", "metrics.agent-box.localhost", "/vmui/", nil, 401},
		{"Host が *.localhost（ログイン済み）", "metrics.agent-box.localhost", "/vmui/", withSession(token, nil), 421},
		{"Host が空（ログインなし）", "", "/vmui/", nil, 401},
		{"知らないホスト名（ログインなし）", "evil.example", "/vmui/", nil, 401},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			res, body := get(t, gw, "GET", tt.host, tt.path, tt.header)
			if res.StatusCode != tt.wantCode {
				t.Errorf("got %d %q, want %d", res.StatusCode, body, tt.wantCode)
			}
			// ログインしていない画面を開くと、一覧のページのログイン画面に移る
			if tt.wantCode == http.StatusSeeOther {
				if got, want := res.Header.Get("Location"), "https://agent-box.example.ts.net/login"; got != want {
					t.Errorf("Location = %q, want %q", got, want)
				}
			}
		})
	}

	// 振り分け先には、セッションの Cookie を渡さない。ほかの Cookie はそのまま届く。
	// 端末には、ゲートウェイが端末のパスワード（Basic 認証）を付ける（ブラウザが付けたものは置き換える）。ほかの画面には付けない
	header := withSession(token, basic("agent", "wrong"))
	header["Cookie"] += "; other=1"
	termAuth := "auth=Basic " + base64.StdEncoding.EncodeToString([]byte("agent:"+tailnetPassword))
	for _, tt := range []struct{ host, path, want string }{
		{"agent-box.example.ts.net:8443", "/", "term host=agent-box.example.ts.net:8443 path=/ query= cookie=other=1 " + termAuth + " "},
		{"agent-box.example.ts.net:8443", "/view/", "view host=agent-box.example.ts.net:8443 path=/view/ query= cookie=other=1 " + termAuth + " "},
		{"agent-box.example.ts.net:8446", "/vmui/", "metrics host=agent-box.example.ts.net:8446 path=/vmui/ query= cookie=other=1 auth=Basic " + base64.StdEncoding.EncodeToString([]byte("agent:wrong")) + " "},
	} {
		if _, body := get(t, gw, "GET", tt.host, tt.path, header); !strings.HasPrefix(body, tt.want) {
			t.Errorf("%s%s: upstream got %q, want prefix %q", tt.host, tt.path, body, tt.want)
		}
	}
}

func TestTailnetLogin(t *testing.T) {
	gw := startTailnetGateway(t, nil, tailnetPassword)

	t.Run("正しいパスワード", func(t *testing.T) {
		res := login(t, gw, "agent", tailnetPassword, map[string]string{"Origin": "https://agent-box.example.ts.net", "Sec-Fetch-Site": "same-origin"})
		if res.StatusCode != http.StatusSeeOther || res.Header.Get("Location") != "/" {
			t.Fatalf("got %d %q", res.StatusCode, res.Header.Get("Location"))
		}
		cookies := res.Cookies()
		if len(cookies) != 1 {
			t.Fatalf("cookies = %v", cookies)
		}
		c := cookies[0]
		if c.Name != sessionCookie || len(c.Value) < 26 || c.Path != "/" || c.Domain != "" || c.MaxAge != 12*60*60 ||
			!c.Secure || !c.HttpOnly || c.SameSite != http.SameSiteStrictMode {
			t.Errorf("cookie = %+v", c)
		}
		// ログインするたびに別の値になる
		if other := newSession(t, gw); other == c.Value {
			t.Error("同じセッション")
		}
	})
	for _, tt := range []struct {
		name, user, password string
		header               map[string]string
		wantCode             int
	}{
		{"パスワードが違う", "agent", "wrong", nil, 303},
		{"パスワードが空", "agent", "", nil, 303},
		{"ユーザー名が違う", "owner", tailnetPassword, nil, 303},
		{"別のサイトからの送信", "agent", tailnetPassword, map[string]string{"Origin": "https://evil.example", "Sec-Fetch-Site": "cross-site"}, 403},
		{"ほかの画面（ポート違い）からの送信", "agent", tailnetPassword, map[string]string{"Origin": "https://agent-box.example.ts.net:8446", "Sec-Fetch-Site": "same-site"}, 403},
	} {
		t.Run(tt.name, func(t *testing.T) {
			res := login(t, gw, tt.user, tt.password, tt.header)
			if res.StatusCode != tt.wantCode || len(res.Cookies()) != 0 {
				t.Errorf("got %d, cookies %v, want %d without cookies", res.StatusCode, res.Cookies(), tt.wantCode)
			}
			if tt.wantCode == http.StatusSeeOther && res.Header.Get("Location") != "/login?failed" {
				t.Errorf("Location = %q", res.Header.Get("Location"))
			}
		})
	}
}

// セッションは 12 時間で切れる
func TestTailnetSessionExpiry(t *testing.T) {
	m := newMetrics()
	a := newTailnetAuth(tailnetHost, "agent", tailnetPassword, m)
	now := time.Now()
	a.now = func() time.Time { return now }
	gw := httptest.NewServer(a.wrap(tailnetSites(testUpstreams(t, nil), tailnetHost, tailnetPassword, m)))
	t.Cleanup(gw.Close)
	token := newSession(t, gw)

	now = now.Add(sessionTTL - time.Second)
	if res, _ := get(t, gw, "GET", tailnetHost, "/", withSession(token, nil)); res.StatusCode != http.StatusOK {
		t.Errorf("期限の前: got %d, want 200", res.StatusCode)
	}
	now = now.Add(time.Second)
	if res, _ := get(t, gw, "GET", tailnetHost, "/", withSession(token, nil)); res.StatusCode != http.StatusUnauthorized {
		t.Errorf("期限: got %d, want 401", res.StatusCode)
	}
}

// パスワードが空なら、tailnet の入口は誰もログインできない
func TestTailnetEmptyPassword(t *testing.T) {
	gw := startTailnetGateway(t, nil, "")
	if res := login(t, gw, "agent", "", nil); res.StatusCode != http.StatusSeeOther || len(res.Cookies()) != 0 {
		t.Errorf("got %d, cookies %v", res.StatusCode, res.Cookies())
	}
}

// SSH の転送の入口では、tailnet のホスト名と、tailscale serve が中継したリクエストを拒否する
func TestLocalRejectsTailnet(t *testing.T) {
	gw := startGateway(t, nil)
	for _, host := range []string{"agent-box.example.ts.net", "agent-box.example.ts.net:8446"} {
		if res, _ := get(t, gw, "GET", host, "/", basic("agent", tailnetPassword)); res.StatusCode != http.StatusMisdirectedRequest {
			t.Errorf("%s: got %d, want 421", host, res.StatusCode)
		}
	}
	// tailscale serve の中継先を誤ってこの入口にした場合（tailscale serve は X-Forwarded-Host を必ず付ける）
	res, _ := get(t, gw, "GET", "metrics.agent-box.localhost", "/vmui/", map[string]string{"X-Forwarded-Host": "metrics.agent-box.localhost"})
	if res.StatusCode != http.StatusForbidden {
		t.Errorf("proxied: got %d, want 403", res.StatusCode)
	}
}

// 画面ごとのポートと入口が、一覧のページ（data-port・data-path）と tailscale serve を設定するスクリプトで一致している
func TestTailnetPortsInSync(t *testing.T) {
	var want []string
	for _, p := range tailnetPorts {
		want = append(want, p)
	}
	slices.Sort(want)

	index, err := web.ReadFile("web/index.html")
	if err != nil {
		t.Fatal(err)
	}
	entries := screens(upstreams{}, newMetrics())
	got := []string{tailnetPorts[""]}
	for _, m := range regexp.MustCompile(`data-host="(\w+)" data-port="(\d+)" data-path="([^"]*)"`).FindAllStringSubmatch(string(index), -1) {
		if tailnetPorts[m[1]] != m[2] {
			t.Errorf("index.html: %s の data-port は %s、tailnetPorts は %s", m[1], m[2], tailnetPorts[m[1]])
		}
		if entries[m[1]].entry != m[3] {
			t.Errorf("index.html: %s の data-path は %s、画面の入口は %s", m[1], m[3], entries[m[1]].entry)
		}
		got = append(got, m[2])
	}
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Errorf("index.html のポート %v、tailnetPorts %v", got, want)
	}

	script, err := os.ReadFile("../system/agent-env-tailnet-serve.sh")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`for port in ([\d ]+); do`).FindSubmatch(script)
	if m == nil {
		t.Fatal("agent-env-tailnet-serve.sh にポートの一覧がありません")
	}
	got = strings.Fields(string(m[1]))
	slices.Sort(got)
	if !slices.Equal(got, want) {
		t.Errorf("agent-env-tailnet-serve.sh のポート %v、tailnetPorts %v", got, want)
	}
}

// 指標は、入口・画面・理由ごとに数え、内部用の入口で Prometheus のテキスト形式で返す
func TestMetrics(t *testing.T) {
	l, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	down := &url.URL{Scheme: "http", Host: l.Addr().String()}
	l.Close()
	up := testUpstreams(t, nil)
	up.llm = down

	m := newMetrics()
	gw := httptest.NewServer(newHandler(up, m))
	t.Cleanup(gw.Close)
	tn := httptest.NewServer(newTailnetHandler(up, tailnetHost, tailnetPassword, m))
	t.Cleanup(tn.Close)
	internal := httptest.NewServer(newInternalHandler(m))
	t.Cleanup(internal.Close)

	get(t, gw, "GET", "dash.agent-box.localhost", "/", nil)
	get(t, gw, "GET", "dash.agent-box.localhost", "/", nil)
	get(t, gw, "GET", "llm.agent-box.localhost", "/", nil)
	get(t, gw, "GET", "evil.example", "/", nil)
	get(t, gw, "GET", "dash.agent-box.localhost", "/", map[string]string{"X-Forwarded-Host": "dash.agent-box.localhost"})
	get(t, gw, "POST", "dash.agent-box.localhost", "/", map[string]string{"Sec-Fetch-Site": "cross-site"})
	login(t, tn, "agent", "wrong", nil)
	get(t, tn, "GET", tailnetHost+":8444", "/", nil)
	token := newSession(t, tn)
	get(t, tn, "GET", tailnetHost+":8444", "/", withSession(token, nil))

	res, body := get(t, internal, "GET", "127.0.0.1", "/metrics", nil)
	if res.StatusCode != http.StatusOK {
		t.Fatalf("got %d %q", res.StatusCode, body)
	}
	want := `# HELP agent_env_gateway_logins_total tailnet の入口のログインの数（結果ごと）
# TYPE agent_env_gateway_logins_total counter
agent_env_gateway_logins_total{result="failure"} 1
agent_env_gateway_logins_total{result="success"} 1
# HELP agent_env_gateway_proxy_errors_total 振り分け先のサービスに接続できなかった数（振り分け先ごと）
# TYPE agent_env_gateway_proxy_errors_total counter
agent_env_gateway_proxy_errors_total{upstream="llm"} 1
# HELP agent_env_gateway_rejected_total 拒否したリクエストの数（入口・理由ごと）
# TYPE agent_env_gateway_rejected_total counter
agent_env_gateway_rejected_total{entry="ssh",reason="cross_origin"} 1
agent_env_gateway_rejected_total{entry="ssh",reason="proxied"} 1
agent_env_gateway_rejected_total{entry="ssh",reason="unknown_host"} 1
agent_env_gateway_rejected_total{entry="tailnet",reason="unauthorized"} 1
# HELP agent_env_gateway_requests_total 振り分けたリクエストの数（入口・画面ごと）
# TYPE agent_env_gateway_requests_total counter
agent_env_gateway_requests_total{entry="ssh",screen="dash"} 2
agent_env_gateway_requests_total{entry="ssh",screen="llm"} 1
agent_env_gateway_requests_total{entry="tailnet",screen="dash"} 1
`
	if body != want {
		t.Errorf("got:\n%s\nwant:\n%s", body, want)
	}
}

// 内部用の入口は、/metrics だけを、Host が 127.0.0.1 か localhost のときだけ返す
func TestInternal(t *testing.T) {
	internal := httptest.NewServer(newInternalHandler(newMetrics()))
	t.Cleanup(internal.Close)
	tests := []struct {
		method, host, path string
		wantCode           int
	}{
		{"GET", "127.0.0.1:8702", "/metrics", 200},
		{"GET", "localhost:8702", "/metrics", 200},
		{"GET", "evil.example:8702", "/metrics", 421}, // DNS リバインディング
		{"GET", "agent-box.localhost", "/metrics", 421},
		{"POST", "127.0.0.1:8702", "/metrics", 405},
		{"GET", "127.0.0.1:8702", "/", 404},
	}
	for _, tt := range tests {
		if res, body := get(t, internal, tt.method, tt.host, tt.path, nil); res.StatusCode != tt.wantCode {
			t.Errorf("%s %s%s: got %d %q, want %d", tt.method, tt.host, tt.path, res.StatusCode, body, tt.wantCode)
		}
	}
}
