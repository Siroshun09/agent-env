package main

import (
	"embed"
	"log/slog"
	"net"
	"net/http"
	"net/http/httputil"
	"net/url"
	"strings"
)

// domain は一覧のページのホスト名。各画面は <名前>.agent-box.localhost で開く。
// *.localhost はブラウザが 127.0.0.1 に解決するので、Mac の DNS の設定は要らない
const domain = "agent-box.localhost"

// tailnetPorts は、tailnet（Tailscale）から開くときの画面ごとのポート（キーは画面の名前、"" は一覧のページ）。
// tailscale serve で使えるホスト名は 1 台に 1 つなので、ポートで別のオリジンにする。
// system/agent-env-tailnet-serve.sh と web/index.html の data-port も合わせる
var tailnetPorts = map[string]string{
	"":        "443",
	"term":    "8443",
	"dash":    "8444",
	"llm":     "8445",
	"metrics": "8446",
	"logs":    "8447",
}

//go:embed web
var web embed.FS

// terminalUser は、ブラウザの端末（ttyd）と tailnet の入口のログインのユーザー名（system/agent-env-terminal.service の -c と合わせる）
const terminalUser = "agent"

type upstreams struct {
	term, view, llm, metrics, logs *url.URL
}

// site は、1 つのオリジンで開く画面
type site struct {
	name    string // 画面の名前（指標で使う）
	handler http.Handler
	entry   string // 画面の入口のパス（別のオリジンのページから移動できるのはここだけ。web/index.html の data-path と合わせる）
	scheme  string // オリジンのスキーム（ブラウザが送る Origin と比べる）
}

// screens は、画面の名前（"" は一覧のページ）ごとの画面を返す（scheme は呼び出し側で決める）
func screens(up upstreams, m *metrics) map[string]site {
	metrics := newProxy("metrics", up.metrics, m)
	logs := newProxy("logs", up.logs, m)

	index := http.NewServeMux()
	index.Handle("GET /{$}", page("web/index.html"))

	// 監視の概要ページ。VictoriaMetrics の問い合わせと、VictoriaLogs の集計（どちらも読み取り）だけを同じオリジンで中継する
	dash := http.NewServeMux()
	dash.Handle("GET /{$}", page("web/dashboard.html"))
	dash.Handle("GET /api/v1/query", metrics)
	dash.Handle("GET /api/v1/query_range", metrics)
	dash.Handle("GET /select/logsql/stats_query_range", logs)

	// ブラウザの端末。/view/ は、端末の内容を読むだけのページ（tmux-viewer）。
	// どちらも、ブラウザの端末と同じパスワードを、中継先が求める
	term := http.NewServeMux()
	term.Handle("/", newProxy("term", up.term, m))
	term.Handle("/view/", newProxy("view", up.view, m))

	return map[string]site{
		"":        {name: "index", handler: index, entry: "/"},
		"dash":    {name: "dash", handler: dash, entry: "/"},
		"term":    {name: "term", handler: term, entry: "/"},
		"llm":     {name: "llm", handler: newLLMProxy(up.llm, m), entry: "/"},
		"metrics": {name: "metrics", handler: metrics, entry: "/vmui/"},
		"logs":    {name: "logs", handler: logs, entry: "/select/vmui/"},
	}
}

// newHandler は、SSH の転送で届くリクエスト（http://<名前>.agent-box.localhost）を、ホスト名で振り分けるハンドラーを返す。
// ホスト名ごとに別のオリジンになるので、ある画面の不具合（XSS など）が、ほかの画面（端末など）に及ばない。
// SSH の認証を通ったリクエストなので、ログインは求めない
func newHandler(up upstreams, m *metrics) http.Handler {
	sites := map[string]site{}
	for name, s := range screens(up, m) {
		host := domain
		if name != "" {
			host = name + "." + domain
		}
		s.scheme = "http"
		sites[host] = s
	}
	return rejectProxied(guard(entrySSH, sites, m), m)
}

// newTailnetHandler は、tailscale serve が中継するリクエスト（https://<host>:<ポート>）を、ポートで振り分けるハンドラーを返す。
// tailscale serve で使えるホスト名は 1 台に 1 つなので、ポートで別のオリジンにする。
// tailnet から届くリクエストには、ホスト名を確認する前に、必ずログインを求める（ログイン画面を除く）。
// tailscale serve は Host ヘッダーを確かめずに中継するので、Host を *.localhost にしてもログインは省けない
func newTailnetHandler(up upstreams, host, password string, m *metrics) http.Handler {
	return newTailnetAuth(host, terminalUser, password, m).wrap(tailnetSites(up, host, password, m))
}

// tailnetSites は、tailnet の入口の画面を、ポートで振り分けるハンドラーを返す。
// 端末には、ブラウザの代わりにゲートウェイが端末のパスワード（Basic 認証）を付ける。iPhone などの Safari（WebKit）は、
// WebSocket の接続に Basic 認証を付けないので、ttyd に拒否されて接続できないため。tailnet の入口のログインは
// 端末と同じユーザー名とパスワードなので、ログインした人に端末のパスワードを改めて求めないだけで、確認が弱くなることはない
func tailnetSites(up upstreams, host, password string, m *metrics) http.Handler {
	sites := map[string]site{}
	for name, s := range screens(up, m) {
		s.scheme = "https"
		if name == "term" {
			s.handler = withBasicAuth(s.handler, terminalUser, password)
		}
		sites[net.JoinHostPort(hostname(host), tailnetPorts[name])] = s
	}
	return guard(entryTailnet, sites, m)
}

// rejectProxied は、tailscale serve が中継したリクエスト（X-Forwarded-Host がある）を拒否する。
// SSH の転送の入口には届かない設定だが、tailscale serve の中継先を誤ってこの入口にしても、
// tailnet から認証なしで開けないようにする
func rejectProxied(h http.Handler, m *metrics) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Forwarded-Host") != "" {
			reject(w, r, m, entrySSH, reasonProxied, http.StatusForbidden)
			return
		}
		h.ServeHTTP(w, r)
	})
}

// guard は、次のリクエストを拒否してから、ホスト名に対応するハンドラーに渡す。
//   - 知らないホスト名（DNS リバインディングで、外部のサイトから PC 内の画面を読まれないように）
//   - 別のオリジンのページからのリクエスト（画面の入口への移動は除く）
func guard(entry string, sites map[string]site, m *metrics) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		s, ok := lookup(sites, r.Host)
		if !ok {
			reject(w, r, m, entry, reasonUnknownHost, http.StatusMisdirectedRequest)
			return
		}
		if !allowed(r, s.scheme, s.entry) {
			reject(w, r, m, entry, reasonCrossOrigin, http.StatusForbidden)
			return
		}
		m.request(entry, s.name)
		// 別のサイトのページに埋め込ませない（クリックジャッキング対策）
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Add("Content-Security-Policy", "frame-ancestors 'none'")
		s.handler.ServeHTTP(w, r)
	})
}

// reject は、リクエストを拒否し、指標とログに残す（応答の本文は拒否の理由）。
// ログの forwarded_for は tailscale serve が付ける送信元で、記録するだけで判断には使わない
func reject(w http.ResponseWriter, r *http.Request, m *metrics, entry, reason string, code int) {
	m.rejected(entry, reason)
	slog.Warn("rejected", "entry", entry, "reason", reason, "method", r.Method, "host", r.Host, "path", r.URL.Path,
		"forwarded_for", r.Header.Get("X-Forwarded-For"))
	http.Error(w, reason, code)
}

// lookup は Host ヘッダーに対応する画面を返す。*.localhost はポートを問わず（Mac で転送するポートは環境による）、
// tailnet のホスト名はポートで画面を選ぶ（ポートが無ければ HTTPS の 443）
func lookup(sites map[string]site, host string) (site, bool) {
	name := hostname(host)
	if s, ok := sites[name]; ok {
		return s, true
	}
	s, ok := sites[tailnetKey(host)]
	return s, ok
}

// tailnetKey は Host ヘッダーを、tailnet の画面を選ぶキー（小文字のホスト名とポート。ポートが無ければ HTTPS の 443）にする
func tailnetKey(host string) string {
	port := "443"
	if _, p, err := net.SplitHostPort(host); err == nil {
		port = p
	}
	return net.JoinHostPort(hostname(host), port)
}

// hostname は Host ヘッダーからポートを除き、小文字にする
func hostname(host string) string {
	if h, _, err := net.SplitHostPort(host); err == nil {
		host = h
	}
	return strings.TrimSuffix(strings.ToLower(host), ".")
}

// allowed は、リクエストが同じオリジン（スキームが scheme）のページから来たか、画面の移動なら true を返す。
// 別のオリジンのページからの画面の移動は、画面の入口（パスが entry）にだけ許す。
// ブラウザ以外（curl など）は Sec-Fetch-* も Origin も送らないので通す
func allowed(r *http.Request, scheme, entry string) bool {
	fetchSite := r.Header.Get("Sec-Fetch-Site")
	if isNavigation(r) {
		switch fetchSite {
		case "", "same-origin", "none": // 画面の中のリンク、アドレスバー、ブックマークなど
			return true
		}
		// 一覧のページから各画面へのリンクなど。入口のほかの URL（GET で何かを変える API など）は、
		// ほかの画面（XSS など）や別のサイトのページから開かせない
		return r.URL.Path == entry
	}
	switch fetchSite {
	case "", "same-origin", "none":
	default: // same-site（ほかの画面）、cross-site
		return false
	}
	origin := r.Header.Get("Origin")
	if origin == "" {
		return true
	}
	u, err := url.Parse(origin)
	return err == nil && u.Scheme == scheme && strings.EqualFold(u.Host, r.Host)
}

// isNavigation は、ブラウザのタブでページを開くリクエスト（iframe などへの埋め込みは除く）なら true を返す
func isNavigation(r *http.Request) bool {
	return (r.Method == http.MethodGet || r.Method == http.MethodHead) &&
		r.Header.Get("Sec-Fetch-Mode") == "navigate" &&
		r.Header.Get("Sec-Fetch-Dest") == "document"
}

// withBasicAuth は、Basic 認証の Authorization ヘッダーを付けて（ブラウザが付けたものは置き換えて）h に渡すハンドラーを返す
func withBasicAuth(h http.Handler, user, password string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		r = r.Clone(r.Context())
		r.SetBasicAuth(user, password)
		h.ServeHTTP(w, r)
	})
}

// newProxy は target にそのまま中継するハンドラーを返す。WebSocket と SSE も扱える。
// name は振り分け先の名前（指標とログで使う）
func newProxy(name string, target *url.URL, m *metrics) *httputil.ReverseProxy {
	return &httputil.ReverseProxy{
		Rewrite: func(pr *httputil.ProxyRequest) {
			pr.SetURL(target)
			// ttyd は Origin と Host が一致するかで、別のサイトからの接続を拒否するので、Host は変えない
			pr.Out.Host = pr.In.Host
		},
		// LLM の応答（SSE）を逐次届ける
		FlushInterval: -1,
		// VictoriaMetrics などは、どのサイトからでも読めるように CORS を許可している。
		// ゲートウェイ経由では、別のサイトのページから読ませない
		ModifyResponse: func(res *http.Response) error {
			for k := range res.Header {
				if strings.HasPrefix(k, "Access-Control-") {
					res.Header.Del(k)
				}
			}
			return nil
		},
		ErrorHandler: func(w http.ResponseWriter, r *http.Request, err error) {
			if r.Context().Err() != nil {
				return // ブラウザが先に接続を切った（サービスの不具合ではない）
			}
			m.proxyError(name)
			slog.Error("proxy failed", "upstream", name, "host", r.Host, "path", r.URL.Path, "err", err)
			http.Error(w, "サービスに接続できません（止まっているか、この PC に無いサービスです）", http.StatusBadGateway)
		},
	}
}

// newLLMProxy は、ローカル LLM（llama-server）に中継するハンドラーを返す。
// llama-server は、ツール（MCP）を有効にすると、Host が 127.0.0.1 か localhost で、Origin が Host と同じオリジンの
// リクエストだけを受け付ける（DNS リバインディングと CSRF の対策）。ゲートウェイの Host（llm.agent-box.localhost など）は
// 拒否されるので、Host を中継先にし、Origin を除く。同じオリジンからのリクエストかは、ゲートウェイが確かめている（allowed）
func newLLMProxy(target *url.URL, m *metrics) http.Handler {
	p := newProxy("llm", target, m)
	p.Rewrite = func(pr *httputil.ProxyRequest) {
		pr.SetURL(target)
		pr.Out.Host = target.Host
		pr.Out.Header.Del("Origin")
	}
	return p
}

// page は埋め込んだページを返すハンドラーを返す
func page(name string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		// 更新が反映されるよう、毎回確認させる
		w.Header().Set("Cache-Control", "no-cache")
		http.ServeFileFS(w, r, web, name)
	})
}
