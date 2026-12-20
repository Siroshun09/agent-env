package main

import (
	"errors"
	"os/exec"
	"strings"
	"testing"
	"time"
)

// TestRunTmux は、実際の tmux で、内容を取り出せることと、サーバーが無いときの扱いを確かめる
func TestRunTmux(t *testing.T) {
	if _, err := exec.LookPath("tmux"); err != nil {
		t.Skip("tmux がありません")
	}
	// テスト専用のソケットのディレクトリを使う（動いている tmux には触れない）
	t.Setenv("TMUX_TMPDIR", t.TempDir())

	if _, err := capturePane(t.Context(), runTmux, "main:"); !errors.Is(err, errNoServer) {
		t.Fatalf("サーバーが無いとき: err = %v, want errNoServer", err)
	}

	// 幅 20 の端末で、折り返す長さの行を表示する
	line := strings.Repeat("0123456789", 3)
	if err := exec.Command("tmux", "new-session", "-d", "-s", "main", "-x", "20", "-y", "5",
		"printf '%s\\n' "+line+"; exec sleep 60").Run(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = exec.Command("tmux", "kill-server").Run() })

	// printf が表示するまで待つ
	var content string
	var err error
	for range 50 {
		if content, err = capturePane(t.Context(), runTmux, "main:"); err != nil || content != "" {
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
	if _, err := capturePane(t.Context(), runTmux, "nosuch:"); err == nil || errors.Is(err, errNoServer) {
		t.Errorf("無いセッション: err = %v", err)
	}
}
