package main

import (
	"bytes"
	"crypto/subtle"
	_ "embed"
	"errors"
	"html/template"
	"io"
	"log"
	"net/http"
	"slices"
	"time"
)

//go:embed page.html
var pageHTML string

var pages = template.Must(template.New("").Parse(pageHTML))

// terminalSession は、ブラウザの端末（ttyd）が使う tmux のセッション（envs/debian-pc/system/agent-env-terminal.service と合わせる）
const terminalSession = "main"

// newHandler は、ペインの一覧（/view/）と、ペインの内容（/view/<番号>）のページと、
// ブラウザの端末のセッションの選ばれているペインの内容のテキスト（/view/current.txt。ブラウザの端末の画面が読む）を返すハンドラーを返す。
// どれも GET だけで、tmux の状態は変えない
func newHandler(tmux tmuxFunc, user, password string) http.Handler {
	s := &server{tmux: tmux}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /view/{$}", s.list)
	mux.HandleFunc("GET /view/current.txt", s.current)
	mux.HandleFunc("GET /view/{num}", s.pane)
	return protect(basicAuth(user, password, mux))
}

type server struct {
	tmux tmuxFunc
}

func (s *server) list(w http.ResponseWriter, r *http.Request) {
	panes, err := listPanes(r.Context(), s.tmux)
	noServer := errors.Is(err, errNoServer)
	if err != nil && !noServer {
		fail(w, err)
		return
	}
	render(w, http.StatusOK, "list", map[string]any{"Panes": panes, "NoServer": noServer})
}

func (s *server) pane(w http.ResponseWriter, r *http.Request) {
	panes, err := listPanes(r.Context(), s.tmux)
	if err != nil && !errors.Is(err, errNoServer) {
		fail(w, err)
		return
	}
	// tmux に渡すのは、tmux が返したペインの ID だけにする（URL の値はそのまま渡さない）
	i := slices.IndexFunc(panes, func(p pane) bool { return p.Num() == r.PathValue("num") })
	if i < 0 {
		render(w, http.StatusNotFound, "notfound", nil)
		return
	}
	p := panes[i]
	content, err := capturePane(r.Context(), s.tmux, p.ID)
	if err != nil {
		fail(w, err)
		return
	}
	render(w, http.StatusOK, "pane", map[string]any{"Pane": p, "Content": content, "Time": time.Now().Format("15:04:05")})
}

func (s *server) current(w http.ResponseWriter, r *http.Request) {
	// 対象「<セッション>:」は、そのセッションの選ばれているウィンドウの、選ばれているペインを指す
	content, err := capturePane(r.Context(), s.tmux, terminalSession+":")
	if errors.Is(err, errNoServer) {
		http.Error(w, err.Error(), http.StatusNotFound)
		return
	}
	if err != nil {
		fail(w, err)
		return
	}
	w.Header().Set("Content-Type", "text/plain; charset=utf-8")
	_, _ = io.WriteString(w, content) // 書き込めなくても（ブラウザが先に切断したなど）、できることはない
}

// render はテンプレート name でページを返す
func render(w http.ResponseWriter, code int, name string, data any) {
	var buf bytes.Buffer
	if err := pages.ExecuteTemplate(&buf, name, data); err != nil {
		fail(w, err)
		return
	}
	w.Header().Set("Content-Type", "text/html; charset=utf-8")
	w.WriteHeader(code)
	_, _ = buf.WriteTo(w) // 書き込めなくても（ブラウザが先に切断したなど）、できることはない
}

func fail(w http.ResponseWriter, err error) {
	log.Printf("error: %v", err)
	http.Error(w, "tmux から読み取れませんでした", http.StatusInternalServerError)
}

// basicAuth は、ブラウザの端末（ttyd）と同じユーザー名とパスワードの Basic 認証を求める。
// realm も ttyd と同じにして、どちらかで入力したパスワードを、ブラウザがもう一方でも使えるようにする
func basicAuth(user, password string, h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		u, p, ok := r.BasicAuth()
		if !ok || subtle.ConstantTimeCompare([]byte(u), []byte(user))&subtle.ConstantTimeCompare([]byte(p), []byte(password)) != 1 {
			w.Header().Set("WWW-Authenticate", `Basic realm="ttyd"`)
			http.Error(w, "Unauthorized", http.StatusUnauthorized)
			return
		}
		h.ServeHTTP(w, r)
	})
}

// protect は、端末の内容を守るためのヘッダーを付ける。
//   - Cache-Control: ブラウザや中継に内容を残さない
//   - Content-Security-Policy: スクリプトは一切動かさず、ほかのサイトの読み込みや埋め込みもさせない
func protect(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		h.ServeHTTP(w, r)
	})
}
