package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"slices"
	"testing"
)

// fakeTmux は、決まった内容を返す tmux。渡された引数を calls に記録する
type fakeTmux struct {
	err   error
	calls [][]string
}

func (f *fakeTmux) run(_ context.Context, args ...string) ([]byte, error) {
	f.calls = append(f.calls, args)
	if f.err != nil {
		return nil, f.err
	}
	return []byte("$ echo '<script>'\n<script>\n\n\n"), nil
}

// get は、method で path を開く（user が空なら、Basic 認証を付けない）
func get(t *testing.T, tmux *fakeTmux, method, path, user, pass string) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(method, path, nil)
	if user != "" {
		req.SetBasicAuth(user, pass)
	}
	rec := httptest.NewRecorder()
	newHandler(tmux.run, "agent", "secret").ServeHTTP(rec, req)
	return rec
}

func TestAuth(t *testing.T) {
	tests := []struct {
		name       string
		user, pass string
		want       int
	}{
		{"パスワードなし", "", "", http.StatusUnauthorized},
		{"パスワード違い", "agent", "wrong", http.StatusUnauthorized},
		{"ユーザー違い", "root", "secret", http.StatusUnauthorized},
		{"正しい", "agent", "secret", http.StatusOK},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			tmux := &fakeTmux{}
			rec := get(t, tmux, http.MethodGet, "/view/current.txt", tt.user, tt.pass)
			if rec.Code != tt.want {
				t.Errorf("status = %d, want %d", rec.Code, tt.want)
			}
			if tt.want == http.StatusUnauthorized {
				if got := rec.Header().Get("WWW-Authenticate"); got != `Basic realm="ttyd"` {
					t.Errorf("WWW-Authenticate = %q", got)
				}
				if len(tmux.calls) != 0 {
					t.Errorf("認証の前に tmux を実行した: %q", tmux.calls)
				}
			}
			// 認証に失敗しても、内容を残さない
			if got := rec.Header().Get("Cache-Control"); got != "no-store" {
				t.Errorf("Cache-Control = %q", got)
			}
		})
	}
}

// TestCurrent は、ブラウザの端末のセッションの選ばれているペインの内容を、テキストのまま返すことを確かめる
func TestCurrent(t *testing.T) {
	tmux := &fakeTmux{}
	rec := get(t, tmux, http.MethodGet, "/view/current.txt", "agent", "secret")
	if rec.Code != http.StatusOK {
		t.Fatalf("status = %d", rec.Code)
	}
	want := [][]string{{"capture-pane", "-p", "-J", "-S", "-2000", "-t", "main:"}}
	if !slices.EqualFunc(tmux.calls, want, slices.Equal) {
		t.Errorf("tmux の引数 = %q, want %q", tmux.calls, want)
	}
	if got := rec.Header().Get("Content-Type"); got != "text/plain; charset=utf-8" {
		t.Errorf("Content-Type = %q", got)
	}
	// 末尾の空行は除く
	if got := rec.Body.String(); got != "$ echo '<script>'\n<script>" {
		t.Errorf("body = %q", got)
	}
}

func TestCurrentNoServer(t *testing.T) {
	rec := get(t, &fakeTmux{err: errNoServer}, http.MethodGet, "/view/current.txt", "agent", "secret")
	if rec.Code != http.StatusNotFound {
		t.Errorf("status = %d", rec.Code)
	}
}

// TestOtherRequests は、ほかのパスと、GET のほかのメソッドは受け付けず、tmux も実行しないことを確かめる
func TestOtherRequests(t *testing.T) {
	tests := []struct {
		method, path string
		want         int
	}{
		{http.MethodGet, "/view/", http.StatusNotFound},
		{http.MethodGet, "/view/3", http.StatusNotFound},
		{http.MethodPost, "/view/current.txt", http.StatusMethodNotAllowed},
		{http.MethodDelete, "/view/current.txt", http.StatusMethodNotAllowed},
	}
	for _, tt := range tests {
		tmux := &fakeTmux{}
		rec := get(t, tmux, tt.method, tt.path, "agent", "secret")
		if rec.Code != tt.want || len(tmux.calls) != 0 {
			t.Errorf("%s %s: status = %d, tmux = %q", tt.method, tt.path, rec.Code, tmux.calls)
		}
	}
}
