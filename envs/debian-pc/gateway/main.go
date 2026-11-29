// agent-env-gateway は、ブラウザから PC 内の画面を開くための入口。
//
// 入口は 2 つあり、どちらの入口で受けたかで認証を決める（Host ヘッダーは送る側が自由に決められるので、認証の判断には使わない）。
//   - SSH の転送の入口（-listen）: Mac からの SSH の転送を 1 本にまとめ、ホスト名で PC 内のサービスに振り分ける。
//     SSH の認証を通っているので、ログインは求めない。
//   - tailnet の入口（-tailnet-listen）: 外出先から、tailscale serve が tailnet（Tailscale）で受けた HTTPS を中継する。
//     ログイン画面のほかは、どのリクエストにもログイン（Cookie）を求める。-tailnet-host を指定したときだけ待ち受ける。
//
// このほか、内部用の入口（-internal-listen）で、指標（/metrics）を返す。VictoriaMetrics が取りに来る。
// ログは journald に出す（時刻は journald が付けるので出さない）。
//
// 外部のライブラリは使わない（標準ライブラリだけ）。
package main

import (
	"flag"
	"log/slog"
	"net/http"
	"net/url"
	"os"
	"time"
)

// 振り分け先のサービス。どれも PC 内の 127.0.0.1 だけで待ち受けている
var defaultUpstreams = upstreams{
	term:    &url.URL{Scheme: "http", Host: "127.0.0.1:7681"}, // ブラウザの端末（ttyd）
	view:    &url.URL{Scheme: "http", Host: "127.0.0.1:7682"}, // 端末の内容を読むだけのページ（tmux-viewer）
	llm:     &url.URL{Scheme: "http", Host: "127.0.0.1:8080"}, // ローカル LLM（llama-server）
	metrics: &url.URL{Scheme: "http", Host: "127.0.0.1:8428"}, // 指標（VictoriaMetrics）
	logs:    &url.URL{Scheme: "http", Host: "127.0.0.1:9428"}, // ログ（VictoriaLogs）
}

func main() {
	addr := flag.String("listen", "127.0.0.1:8700", "SSH の転送の入口のアドレス")
	tailnetAddr := flag.String("tailnet-listen", "127.0.0.1:8701", "tailnet の入口（tailscale serve の中継先）のアドレス")
	tailnetHost := flag.String("tailnet-host", "", "tailnet でのこの PC のホスト名（例: agent-box.example.ts.net）。空なら tailnet の入口は待ち受けない")
	internalAddr := flag.String("internal-listen", "127.0.0.1:8702", "内部用の入口（指標）のアドレス")
	flag.Parse()

	slog.SetDefault(slog.New(slog.NewTextHandler(os.Stderr, &slog.HandlerOptions{ReplaceAttr: dropTime})))
	m := newMetrics()
	errc := make(chan error)
	go func() { errc <- serve(*addr, newHandler(defaultUpstreams, m)) }()
	go func() { errc <- serve(*internalAddr, newInternalHandler(m)) }()
	if *tailnetHost != "" {
		// ログインのパスワード（ブラウザの端末と同じ）。コマンドラインに出さないよう、環境変数で受け取る
		password := os.Getenv("TERMINAL_PASSWORD")
		if password == "" {
			fatal("-tailnet-host を使うには、環境変数 TERMINAL_PASSWORD が必要です")
		}
		go func() { errc <- serve(*tailnetAddr, newTailnetHandler(defaultUpstreams, *tailnetHost, password, m)) }()
	}
	fatal("stopped", "err", <-errc)
}

// fatal は、エラーをログに出して終了する
func fatal(msg string, args ...any) {
	slog.Error(msg, args...)
	os.Exit(1)
}

// dropTime は、ログから時刻を除く（journald が付ける）
func dropTime(groups []string, a slog.Attr) slog.Attr {
	if len(groups) == 0 && a.Key == slog.TimeKey {
		return slog.Attr{}
	}
	return a
}

func serve(addr string, h http.Handler) error {
	srv := &http.Server{
		Addr:    addr,
		Handler: h,
		// 端末（WebSocket）と LLM の応答（SSE）は長く続くので、読み書き全体の時間は制限しない
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
	}
	slog.Info("listening", "addr", addr)
	return srv.ListenAndServe()
}
