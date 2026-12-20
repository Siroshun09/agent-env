package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"testing"
)

const testPanes = "%0|#|main:1.1|#|1|#|claude|#|/home/agent/work\n" +
	"%3|#|main:1.2|#|0|#|bash|#|/tmp/<b>\n"

// fakeTmux は、決まった一覧と内容を返す tmux。渡された引数を calls に記録する
type fakeTmux struct {
	panes string
	err   error
	calls [][]string
}

func (f *fakeTmux) run(_ context.Context, args ...string) ([]byte, error) {
	f.calls = append(f.calls, args)
	if f.err != nil {
		return nil, f.err
	}
	if args[0] == "capture-pane" {
		return []byte("$ echo '<script>'\n<script>\n\n\n"), nil
	}
	return []byte(f.panes), nil
}

// get は、正しいパスワードで path を開く
func get(t *testing.T, tmux *fakeTmux, path string) (*http.Response, string) {
	t.Helper()
	req := httptest.NewRequest(http.MethodGet, path, nil)
	req.SetBasicAuth("agent", "secret")
	rec := httptest.NewRecorder()
	newHandler(tmux.run, "main", "agent", "secret").ServeHTTP(rec, req)
	return rec.Result(), rec.Body.String()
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
			tmux := &fakeTmux{panes: testPanes}
			req := httptest.NewRequest(http.MethodGet, "/view/3", nil)
			if tt.user != "" {
				req.SetBasicAuth(tt.user, tt.pass)
			}
			rec := httptest.NewRecorder()
			newHandler(tmux.run, "main", "agent", "secret").ServeHTTP(rec, req)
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

func TestList(t *testing.T) {
	res, body := get(t, &fakeTmux{panes: testPanes}, "/view/")
	if res.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", res.StatusCode)
	}
	for _, want := range []string{
		`<a href="/view/0#end"><span class="mark">●</span><b>main:1.1</b> claude`,
		`<a href="/view/3#end"><span class="mark"></span><b>main:1.2</b> bash`,
		`/tmp/&lt;b&gt;`, // HTML として解釈させない
	} {
		if !strings.Contains(body, want) {
			t.Errorf("body に %q がありません:\n%s", want, body)
		}
	}
	if !strings.Contains(res.Header.Get("Content-Security-Policy"), "default-src 'none'") {
		t.Errorf("Content-Security-Policy = %q", res.Header.Get("Content-Security-Policy"))
	}
}

func TestListNoServer(t *testing.T) {
	res, body := get(t, &fakeTmux{err: errNoServer}, "/view/")
	if res.StatusCode != http.StatusOK || !strings.Contains(body, "tmux が動いていません") {
		t.Errorf("status = %d, body:\n%s", res.StatusCode, body)
	}
}

func TestPane(t *testing.T) {
	tmux := &fakeTmux{panes: testPanes}
	res, body := get(t, tmux, "/view/3")
	if res.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", res.StatusCode)
	}
	want := []string{"capture-pane", "-p", "-J", "-S", "-2000", "-t", "%3"}
	if !slices.ContainsFunc(tmux.calls, func(args []string) bool { return slices.Equal(args, want) }) {
		t.Errorf("tmux の引数 = %q, want %q", tmux.calls, want)
	}
	// 内容は HTML として解釈させず、末尾の空行は除く
	if !strings.Contains(body, "<pre>$ echo &#39;&lt;script&gt;&#39;\n&lt;script&gt;</pre>") {
		t.Errorf("body:\n%s", body)
	}
	if !strings.Contains(body, `<a href="/view/3#end">更新</a>`) {
		t.Errorf("更新のリンクがありません:\n%s", body)
	}
}

// TestCurrent は、/view/current.txt がセッションの選ばれているペインの内容を、テキストのまま返すことを確かめる
func TestCurrent(t *testing.T) {
	tmux := &fakeTmux{panes: testPanes}
	res, body := get(t, tmux, "/view/current.txt")
	if res.StatusCode != http.StatusOK {
		t.Fatalf("status = %d", res.StatusCode)
	}
	want := [][]string{{"capture-pane", "-p", "-J", "-S", "-2000", "-t", "main:"}}
	if !slices.EqualFunc(tmux.calls, want, slices.Equal) {
		t.Errorf("tmux の引数 = %q, want %q", tmux.calls, want)
	}
	if got := res.Header.Get("Content-Type"); got != "text/plain; charset=utf-8" {
		t.Errorf("Content-Type = %q", got)
	}
	if body != "$ echo '<script>'\n<script>" {
		t.Errorf("body = %q", body)
	}
}

func TestCurrentNoServer(t *testing.T) {
	res, _ := get(t, &fakeTmux{err: errNoServer}, "/view/current.txt")
	if res.StatusCode != http.StatusNotFound {
		t.Errorf("status = %d", res.StatusCode)
	}
}

// TestPaneNotFound は、一覧に無いペインは 404 にし、tmux に渡さないことを確かめる
func TestPaneNotFound(t *testing.T) {
	for _, path := range []string{"/view/9", "/view/abc", "/view/%253", "/view/-3", "/view/+3"} {
		t.Run(path, func(t *testing.T) {
			tmux := &fakeTmux{panes: testPanes}
			res, body := get(t, tmux, path)
			if res.StatusCode != http.StatusNotFound || !strings.Contains(body, "ペインがありません") {
				t.Errorf("status = %d, body:\n%s", res.StatusCode, body)
			}
			if len(tmux.calls) != 1 { // list-panes だけ
				t.Errorf("tmux の実行 = %q", tmux.calls)
			}
		})
	}
}

// TestReadOnly は、GET のほかは受け付けないことを確かめる
func TestReadOnly(t *testing.T) {
	for _, method := range []string{http.MethodPost, http.MethodPut, http.MethodDelete} {
		req := httptest.NewRequest(method, "/view/3", nil)
		req.SetBasicAuth("agent", "secret")
		rec := httptest.NewRecorder()
		newHandler((&fakeTmux{panes: testPanes}).run, "main", "agent", "secret").ServeHTTP(rec, req)
		if rec.Code != http.StatusMethodNotAllowed {
			t.Errorf("%s: status = %d", method, rec.Code)
		}
	}
}
