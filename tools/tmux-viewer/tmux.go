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

// pane は tmux のペイン
type pane struct {
	ID      string // ペインの ID（%3 など）。tmux のサーバーが動いている間は変わらない
	Name    string // セッション:ウィンドウ.ペイン（main:1.2 など）
	Active  bool   // 選ばれているウィンドウの、選ばれているペインか
	Command string // 実行中のコマンド
	Path    string // 作業ディレクトリ
}

// Num は、URL に使うペインの番号（ID から % を除いたもの）
func (p pane) Num() string {
	return strings.TrimPrefix(p.ID, "%")
}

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

// fieldSep は、list-panes の出力の項目の区切り。tmux は出力の制御文字（タブなど）を _ に置き換えるので、
// 名前に使われることのない文字列にする。どんな文字も入りうる作業ディレクトリは、最後の項目にする
const fieldSep = "|#|"

var paneFormat = strings.Join([]string{
	"#{pane_id}",
	"#{session_name}:#{window_index}.#{pane_index}",
	"#{&&:#{pane_active},#{window_active}}",
	"#{pane_current_command}",
	"#{pane_current_path}",
}, fieldSep)

// listPanes は、すべてのセッションのペインを tmux の順（セッション、ウィンドウ、ペイン）で返す
func listPanes(ctx context.Context, tmux tmuxFunc) ([]pane, error) {
	out, err := tmux(ctx, "list-panes", "-a", "-F", paneFormat)
	if err != nil {
		return nil, err
	}
	var panes []pane
	for line := range strings.Lines(string(out)) {
		f := strings.SplitN(strings.TrimSuffix(line, "\n"), fieldSep, 5)
		if len(f) != 5 {
			return nil, fmt.Errorf("list-panes の出力を読めません: %q", line)
		}
		panes = append(panes, pane{ID: f[0], Name: f[1], Active: f[2] == "1", Command: f[3], Path: f[4]})
	}
	return panes, nil
}

// scrollback は、画面より上（スクロールバック）から含める行数
const scrollback = 2000

// capturePane は、ペイン id の内容をテキストで返す。
// -J で、端末の幅で折り返した行を元の 1 行に戻す（コピーしたときに、余計な改行が入らない）
func capturePane(ctx context.Context, tmux tmuxFunc, id string) (string, error) {
	out, err := tmux(ctx, "capture-pane", "-p", "-J", "-S", "-"+strconv.Itoa(scrollback), "-t", id)
	if err != nil {
		return "", err
	}
	// 画面の下の、まだ何も表示していない行を除く
	return strings.TrimRight(string(out), "\n"), nil
}
