package main

import (
	"context"
	"errors"
	"os/exec"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestListPanes(t *testing.T) {
	out := "%0|#|main:1.1|#|1|#|claude|#|/home/agent/work\n" +
		"%3|#|my sess:2.1|#|0|#|bash|#|/tmp/a |#| b\n"
	tmux := func(_ context.Context, args ...string) ([]byte, error) {
		if !slices.Equal(args, []string{"list-panes", "-a", "-F", paneFormat}) {
			t.Errorf("args = %q", args)
		}
		return []byte(out), nil
	}
	got, err := listPanes(t.Context(), tmux)
	if err != nil {
		t.Fatal(err)
	}
	want := []pane{
		{ID: "%0", Name: "main:1.1", Active: true, Command: "claude", Path: "/home/agent/work"},
		{ID: "%3", Name: "my sess:2.1", Active: false, Command: "bash", Path: "/tmp/a |#| b"},
	}
	if !slices.Equal(got, want) {
		t.Errorf("got %+v, want %+v", got, want)
	}
}

// TestRunTmux は、実際の tmux で、一覧と内容を取り出せることと、サーバーが無いときの扱いを確かめる
func TestRunTmux(t *testing.T) {
	if _, err := exec.LookPath("tmux"); err != nil {
		t.Skip("tmux がありません")
	}
	// テスト専用のソケットのディレクトリを使う（動いている tmux には触れない）
	t.Setenv("TMUX_TMPDIR", t.TempDir())

	if _, err := listPanes(t.Context(), runTmux); !errors.Is(err, errNoServer) {
		t.Fatalf("サーバーが無いとき: err = %v, want errNoServer", err)
	}

	// 幅 20 の端末で、折り返す長さの行を表示する
	line := strings.Repeat("0123456789", 3)
	if err := exec.Command("tmux", "new-session", "-d", "-s", "main", "-x", "20", "-y", "5",
		"printf '%s\\n' "+line+"; exec sleep 60").Run(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = exec.Command("tmux", "kill-server").Run() })

	panes, err := listPanes(t.Context(), runTmux)
	if err != nil {
		t.Fatal(err)
	}
	if len(panes) != 1 || panes[0].Name != "main:0.0" || !panes[0].Active {
		t.Fatalf("panes = %+v", panes)
	}
	// printf が表示するまで待つ
	var content string
	for range 50 {
		if content, err = capturePane(t.Context(), runTmux, panes[0].ID); err != nil || content != "" {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if err != nil {
		t.Fatal(err)
	}
	if content != line {
		t.Errorf("content = %q, want %q（折り返した行は 1 行に戻す）", content, line)
	}
	if _, err := capturePane(t.Context(), runTmux, "%99"); err == nil || errors.Is(err, errNoServer) {
		t.Errorf("無いペイン: err = %v", err)
	}
}
