// agent-env-tmux-viewer は、tmux のペインの内容を、読むだけのページ（テキスト）として返す。
//
// ブラウザの端末の画面も、/view/current.txt（選ばれているペインの内容のテキスト）を読んで、同じ画面の中に重ねて表示する。
//
// ブラウザの端末（ttyd）は画面を canvas に描くので、スマホでは文字を選んでコピーできない。
// このページはペインの内容をただのテキストとして返すので、ブラウザの機能で選んでコピーできる。
// 読むだけで、ペインに入力する機能は持たない。
//
// tmux のソケットに接続するため、tmux のサーバーと同じユーザーで動かす。
// ブラウザの端末と同じ内容が見えるので、ブラウザの端末と同じユーザー名とパスワードの Basic 認証を求める。
//
// 外部のライブラリは使わない（標準ライブラリだけ）。
package main

import (
	"flag"
	"log"
	"net/http"
	"os"
	"time"
)

func main() {
	addr := flag.String("listen", "127.0.0.1:7682", "待ち受けるアドレス")
	user := flag.String("user", "agent", "Basic 認証のユーザー名")
	session := flag.String("session", "main", "ブラウザの端末（ttyd）が使う tmux のセッション（/view/current.txt で返す）")
	flag.Parse()

	// コマンドラインに出さないよう、環境変数で受け取る
	password := os.Getenv("TERMINAL_PASSWORD")
	if password == "" {
		log.Fatal("環境変数 TERMINAL_PASSWORD が必要です")
	}

	srv := &http.Server{
		Addr:              *addr,
		Handler:           newHandler(runTmux, *session, *user, password),
		ReadHeaderTimeout: 10 * time.Second,
	}
	log.Printf("listening on %s", *addr)
	log.Fatal(srv.ListenAndServe())
}
