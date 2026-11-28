package main

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"log/slog"
	"net/http"
	"sync"
	"time"
)

const (
	// sessionCookie は、tailnet の入口でログインしたことを表す Cookie の名前。
	// __Host- で始まる名前は、ブラウザが Secure・Path=/・Domain なしでしか保存しないので、ほかのホストから上書きされない
	sessionCookie = "__Host-agent-box-session"
	// sessionTTL は、ログインの有効期間
	sessionTTL = 12 * time.Hour
	// loginPath は、ログイン画面のパス（一覧のページのオリジンでだけ開ける）
	loginPath = "/login"
)

// tailnetAuth は、tailnet の入口のログイン（ログイン画面と Cookie）。
// Cookie はポートを区別しないので、一覧のページで 1 回ログインすれば、ほかのポートの画面も開ける。
// Cookie の値は推測できない乱数で、有効なものはゲートウェイが覚えているので、署名は要らない。
// 再起動すると、すべてログアウトする
type tailnetAuth struct {
	user, password string
	index          string // 一覧のページ（ログイン画面）のホスト名とポート
	loginURL       string
	now            func() time.Time
	metrics        *metrics

	mu       sync.Mutex
	sessions map[[sha256.Size]byte]time.Time // Cookie の値の SHA-256 → 期限
}

func newTailnetAuth(host, user, password string, m *metrics) *tailnetAuth {
	return &tailnetAuth{
		user:     user,
		password: password,
		index:    tailnetKey(host),
		loginURL: "https://" + hostname(host) + loginPath,
		now:      time.Now,
		metrics:  m,
		sessions: map[[sha256.Size]byte]time.Time{},
	}
}

// wrap は、ログイン済みのリクエストだけを h に渡すハンドラーを返す。
// ログイン画面のほかは、ホスト名を確認する前に、ログインを確認する
func (a *tailnetAuth) wrap(h http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == loginPath && tailnetKey(r.Host) == a.index {
			a.login(w, r)
			return
		}
		if !a.loggedIn(r) {
			// ログが増えすぎないよう、指標だけに残す（ログインの有効期限が切れた画面が、定期的に問い合わせることもある）
			a.metrics.rejected(entryTailnet, reasonUnauthorized)
			if isNavigation(r) {
				http.Redirect(w, r, a.loginURL, http.StatusSeeOther)
				return
			}
			http.Error(w, reasonUnauthorized, http.StatusUnauthorized)
			return
		}
		h.ServeHTTP(w, withoutCookie(r, sessionCookie))
	})
}

// login は、ログイン画面を返し、送られたユーザー名とパスワードが正しければ Cookie を発行する
func (a *tailnetAuth) login(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("X-Frame-Options", "DENY")
	w.Header().Set("Content-Security-Policy", "frame-ancestors 'none'")
	switch r.Method {
	case http.MethodGet, http.MethodHead:
		page("web/login.html").ServeHTTP(w, r)
	case http.MethodPost:
		// 別のサイトのページから送らせない（ログイン CSRF）
		if !allowed(r, "https", loginPath) {
			reject(w, r, a.metrics, entryTailnet, reasonCrossOrigin, http.StatusForbidden)
			return
		}
		r.Body = http.MaxBytesReader(w, r.Body, 4096)
		// forwarded_for は tailscale serve が付ける送信元（tailnet での IP）。記録するだけで判断には使わない
		ok := a.valid(r.PostFormValue("user"), r.PostFormValue("password"))
		a.metrics.login(ok)
		if !ok {
			slog.Warn("login failed", "forwarded_for", r.Header.Get("X-Forwarded-For"))
			http.Redirect(w, r, loginPath+"?failed", http.StatusSeeOther)
			return
		}
		slog.Info("login", "forwarded_for", r.Header.Get("X-Forwarded-For"))
		http.SetCookie(w, &http.Cookie{
			Name:     sessionCookie,
			Value:    a.newSession(),
			Path:     "/",
			MaxAge:   int(sessionTTL.Seconds()),
			Secure:   true,
			HttpOnly: true,                    // ページの JavaScript から読ませない
			SameSite: http.SameSiteStrictMode, // 別のサイトからの遷移では送らせない
		})
		http.Redirect(w, r, "/", http.StatusSeeOther)
	default:
		w.Header().Set("Allow", "GET, HEAD, POST")
		http.Error(w, "method not allowed", http.StatusMethodNotAllowed)
	}
}

// valid は、ユーザー名とパスワードが正しければ true を返す。
// パスワードが空のときは誰も通さない。比較にかかる時間から、パスワードを推測されないようにする
func (a *tailnetAuth) valid(user, password string) bool {
	return a.password != "" &&
		subtle.ConstantTimeCompare([]byte(user), []byte(a.user))&subtle.ConstantTimeCompare([]byte(password), []byte(a.password)) == 1
}

// newSession は、新しいセッションを覚え、Cookie の値を返す
func (a *tailnetAuth) newSession() string {
	token := rand.Text()
	now := a.now()
	a.mu.Lock()
	defer a.mu.Unlock()
	for k, exp := range a.sessions {
		if !now.Before(exp) {
			delete(a.sessions, k)
		}
	}
	a.sessions[sha256.Sum256([]byte(token))] = now.Add(sessionTTL)
	return token
}

// loggedIn は、リクエストに有効なセッションの Cookie があれば true を返す
func (a *tailnetAuth) loggedIn(r *http.Request) bool {
	c, err := r.Cookie(sessionCookie)
	if err != nil {
		return false
	}
	a.mu.Lock()
	defer a.mu.Unlock()
	exp, ok := a.sessions[sha256.Sum256([]byte(c.Value))]
	return ok && a.now().Before(exp)
}

// withoutCookie は、名前が name の Cookie を除いたリクエストを返す（振り分け先のサービスに、セッションを渡さない）
func withoutCookie(r *http.Request, name string) *http.Request {
	cookies := r.Cookies()
	r = r.Clone(r.Context())
	r.Header.Del("Cookie")
	for _, c := range cookies {
		if c.Name != name {
			r.AddCookie(c)
		}
	}
	return r
}
