package main

import (
	"crypto/subtle"
	"errors"
	"io"
	"log"
	"net/http"
)

// terminalSession は、ブラウザの端末（ttyd）が使う tmux のセッション（envs/debian-pc/system/agent-env-terminal.service と合わせる）
const terminalSession = "main"

// newHandler は、ブラウザの端末のセッションの、選ばれているペインの内容をテキストで返すハンドラー（GET /view/current.txt）を返す。
// ブラウザの端末の画面が「履歴」で読む。tmux の状態は変えない
func newHandler(tmux tmuxFunc, user, password string) http.Handler {
	mux := http.NewServeMux()
	mux.HandleFunc("GET /view/current.txt", func(w http.ResponseWriter, r *http.Request) {
		// 対象「<セッション>:」は、そのセッションの選ばれているウィンドウの、選ばれているペインを指す
		content, err := capturePane(r.Context(), tmux, terminalSession+":")
		if errors.Is(err, errNoServer) {
			http.Error(w, err.Error(), http.StatusNotFound)
			return
		}
		if err != nil {
			log.Printf("error: %v", err)
			http.Error(w, "tmux から読み取れませんでした", http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		_, _ = io.WriteString(w, content) // 書き込めなくても（ブラウザが先に切断したなど）、できることはない
	})
	return protect(basicAuth(user, password, mux))
}

// basicAuth は、ブラウザの端末（ttyd）と同じユーザー名とパスワードの Basic 認証を求める。
// realm も ttyd と同じにして、ブラウザの端末で入力したパスワードを、ブラウザがここでも使えるようにする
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
//   - Content-Security-Policy: 直接開かれても、スクリプトは一切動かさず、ほかのサイトの読み込みや埋め込みもさせない
func protect(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'")
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		h.ServeHTTP(w, r)
	})
}
