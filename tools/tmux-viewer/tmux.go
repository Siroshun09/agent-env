package main

import (
	"context"
	"errors"
	"fmt"
	"os/exec"
	"strconv"
	"strings"
	"time"
)

// tmuxFunc は tmux を引数 args で実行し、標準出力を返す（テストでは差し替える）
type tmuxFunc func(ctx context.Context, args ...string) ([]byte, error)

// errNoServer は、tmux のサーバーが動いていないこと（ブラウザの端末をまだ開いていないなど）を表す
var errNoServer = errors.New("tmux のサーバーが動いていません")

// runTmux は tmux を実行する。tmux のサーバーが動いていなければ errNoServer を返す
func runTmux(ctx context.Context, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "tmux", args...).Output()
	if exitErr, ok := errors.AsType[*exec.ExitError](err); ok {
		msg := strings.TrimSpace(string(exitErr.Stderr))
		if strings.HasPrefix(msg, "no server running") || strings.HasPrefix(msg, "error connecting to") {
			return nil, errNoServer
		}
		return nil, fmt.Errorf("tmux %s: %w: %s", args[0], err, msg)
	}
	return out, err
}

// scrollback は、画面より上（スクロールバック）から含める行数
const scrollback = 2000

// capturePane は、ペイン target（tmux の対象の書き方）の内容をテキストで返す。
// -J で、端末の幅で折り返した行を元の 1 行に戻す（コピーしたときに、余計な改行が入らない）
func capturePane(ctx context.Context, tmux tmuxFunc, target string) (string, error) {
	out, err := tmux(ctx, "capture-pane", "-p", "-J", "-S", "-"+strconv.Itoa(scrollback), "-t", target)
	if err != nil {
		return "", err
	}
	// 画面の下の、まだ何も表示していない行を除く
	return strings.TrimRight(string(out), "\n"), nil
}
