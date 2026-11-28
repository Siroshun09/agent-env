package main

import (
	"cmp"
	"fmt"
	"maps"
	"net/http"
	"slices"
	"strings"
	"sync"
)

// 入口の名前（指標とログで使う）
const (
	entrySSH     = "ssh"     // SSH の転送の入口
	entryTailnet = "tailnet" // tailnet の入口
)

// 拒否の理由（指標とログで使い、応答の本文にもする）
const (
	reasonUnknownHost  = "unknown_host" // 知らないホスト名
	reasonCrossOrigin  = "cross_origin" // 別のオリジンのページからのリクエスト
	reasonProxied      = "proxied"      // SSH の転送の入口に、tailscale serve が中継したリクエスト
	reasonUnauthorized = "unauthorized" // tailnet の入口で、ログインしていない
)

// metricHelp は、指標ごとの説明（すべて増えるだけのカウンター）
var metricHelp = map[string]string{
	"agent_env_gateway_requests_total":     "振り分けたリクエストの数（入口・画面ごと）",
	"agent_env_gateway_rejected_total":     "拒否したリクエストの数（入口・理由ごと）",
	"agent_env_gateway_logins_total":       "tailnet の入口のログインの数（結果ごと）",
	"agent_env_gateway_proxy_errors_total": "振り分け先のサービスに接続できなかった数（振り分け先ごと）",
}

// metrics は、ゲートウェイの指標。内部用の入口の /metrics で、Prometheus のテキスト形式で返す。
// ラベルの値は、コードに書いた決まった値だけにする。ホスト名やパスなど、リクエストの中身は入れない
// （送る側が値を決められ、系列が際限なく増えるので）
type metrics struct {
	mu     sync.Mutex
	counts map[series]uint64
}

// series は、1 つの系列（指標の名前と、Prometheus の形式のラベル。例: entry="ssh",screen="dash"）
type series struct {
	name, labels string
}

func newMetrics() *metrics {
	m := &metrics{counts: map[series]uint64{}}
	// ログインの数は 0 から出しておく（最初の 1 回目から、増えたことがわかるように）
	for _, result := range []string{"success", "failure"} {
		m.counts[series{"agent_env_gateway_logins_total", labels("result", result)}] = 0
	}
	return m
}

func (m *metrics) request(entry, screen string) {
	m.inc("agent_env_gateway_requests_total", "entry", entry, "screen", screen)
}

func (m *metrics) rejected(entry, reason string) {
	m.inc("agent_env_gateway_rejected_total", "entry", entry, "reason", reason)
}

func (m *metrics) login(ok bool) {
	result := "failure"
	if ok {
		result = "success"
	}
	m.inc("agent_env_gateway_logins_total", "result", result)
}

func (m *metrics) proxyError(upstream string) {
	m.inc("agent_env_gateway_proxy_errors_total", "upstream", upstream)
}

// inc は、名前が name で、ラベルが kv（名前と値を交互に並べる）の系列を 1 増やす
func (m *metrics) inc(name string, kv ...string) {
	s := series{name, labels(kv...)}
	m.mu.Lock()
	defer m.mu.Unlock()
	m.counts[s]++
}

// labels は、ラベルの名前と値を交互に並べた kv を、Prometheus の形式にする
// （値はコードに書いた英数字だけなので、Go の %q のエスケープで足りる）
func labels(kv ...string) string {
	pairs := make([]string, 0, len(kv)/2)
	for i := 0; i+1 < len(kv); i += 2 {
		pairs = append(pairs, fmt.Sprintf("%s=%q", kv[i], kv[i+1]))
	}
	return strings.Join(pairs, ",")
}

// ServeHTTP は、すべての系列を Prometheus のテキスト形式で返す
func (m *metrics) ServeHTTP(w http.ResponseWriter, _ *http.Request) {
	m.mu.Lock()
	counts := maps.Clone(m.counts)
	m.mu.Unlock()

	keys := slices.SortedFunc(maps.Keys(counts), func(a, b series) int {
		return cmp.Or(strings.Compare(a.name, b.name), strings.Compare(a.labels, b.labels))
	})
	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	prev := ""
	for _, s := range keys {
		if s.name != prev {
			fmt.Fprintf(w, "# HELP %s %s\n# TYPE %s counter\n", s.name, metricHelp[s.name], s.name)
			prev = s.name
		}
		fmt.Fprintf(w, "%s{%s} %d\n", s.name, s.labels, counts[s])
	}
}

// newInternalHandler は、内部用の入口（VictoriaMetrics が指標を取りに来る）のハンドラーを返す。
// この入口は tailscale serve の中継先にも、ほかの入口の振り分け先にもしないので、PC の外からは届かない。
// PC 内のブラウザで開いた外部のサイトに、DNS リバインディングで読まれないよう、Host は 127.0.0.1 と localhost だけにする
func newInternalHandler(m *metrics) http.Handler {
	mux := http.NewServeMux()
	mux.Handle("GET /metrics", m)
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch hostname(r.Host) {
		case "127.0.0.1", "localhost":
			mux.ServeHTTP(w, r)
		default:
			http.Error(w, reasonUnknownHost, http.StatusMisdirectedRequest)
		}
	})
}
