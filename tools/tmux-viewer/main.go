// agent-env-tmux-viewer は、ブラウザの端末（ttyd + tmux）の、選ばれているペインの内容（スクロールバックを含む）をテキストで返す。
//
// ブラウザの端末の画面に届くのは tmux が描き直した画面だけなので、画面より上の行は tmux から読む。
// 画面の「履歴」がこれを読み、テキストとして重ねて表示する（スマホでも文字を選んでコピーできる）。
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
	flag.Parse()

	// コマンドラインに出さないよう、環境変数で受け取る
	password := os.Getenv("TERMINAL_PASSWORD")
	if password == "" {
		log.Fatal("環境変数 TERMINAL_PASSWORD が必要です")
	}

	srv := &http.Server{
		Addr:              *addr,
		Handler:           newHandler(runTmux, *user, password),
		ReadHeaderTimeout: 10 * time.Second,
	}
	log.Printf("listening on %s", *addr)
	log.Fatal(srv.ListenAndServe())
}
