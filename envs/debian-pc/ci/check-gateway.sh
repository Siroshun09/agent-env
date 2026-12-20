#!/usr/bin/env bash
# ゲートウェイとブラウザの端末を、ユニットの ExecStart で起動して確認する。VictoriaMetrics と VictoriaLogs（monitoring-up が起動している）は、ゲートウェイの指標の取得と、概要ページの問い合わせの確認に使う。
# Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

cmd="$(sed -n 's/^ExecStart=//p' /etc/systemd/system/agent-env-gateway.service)"
set -a && . /etc/agent-env/terminal.env && set +a
(setpriv --reuid=nobody --regid=nogroup --clear-groups env TAILNET_HOST=agent-box.example.ts.net TERMINAL_PASSWORD="${TERMINAL_PASSWORD}" \
  bash -c "exec ${cmd}" > /tmp/gateway.log 2>&1 &)
for _ in $(seq 30); do curl -s -o /dev/null -H 'Host: agent-box.localhost:8700' http://127.0.0.1:8700/ && break; sleep 1; done
# gw_code <Host> <パス> [curl の引数...]
gw_code() { local host="$1" path="$2"; shift 2; curl -s -o /dev/null -w '%{http_code}' -H "Host: ${host}" "$@" "http://127.0.0.1:8700${path}"; }
test "$(gw_code agent-box.localhost:8700 /)" = 200
test "$(gw_code dash.agent-box.localhost:8700 /)" = 200
test "$(gw_code evil.example:8700 /)" = 421
# tailnet の入口（tailscale serve の中継先）: 画面をポートで選び、Host に関係なく、ログイン画面のほかは、どのリクエストにもログインを求める
tn_code() { local host="$1" path="$2"; shift 2; curl -s -o /dev/null -w '%{http_code}' -H "Host: ${host}" "$@" "http://127.0.0.1:8701${path}"; }
# tn_login <パスワード>: ログインし、セッションの Cookie の値を出力する（ログインできなければ空）
tn_login() { curl -s -o /dev/null -D - -H 'Host: agent-box.example.ts.net' --data-urlencode user=agent --data-urlencode "password=$1" \
  http://127.0.0.1:8701/login | sed -n 's/^set-cookie: __Host-agent-box-session=\([^;]*\).*/\1/Ip'; }
test -z "$(tn_login wrong)"
session="$(tn_login "${TERMINAL_PASSWORD}")"
test -n "${session}"
tn_cookie="Cookie: __Host-agent-box-session=${session}"
test "$(tn_code agent-box.example.ts.net /login)" = 200
test "$(tn_code agent-box.example.ts.net / -H "${tn_cookie}")" = 200
test "$(tn_code agent-box.example.ts.net:8444 / -H "${tn_cookie}")" = 200
test "$(tn_code agent-box.example.ts.net:8444 /)" = 401
test "$(tn_code agent-box.example.ts.net:8444 / -u "agent:${TERMINAL_PASSWORD}")" = 401
test "$(tn_code agent-box.example.ts.net:8444 / -H 'Cookie: __Host-agent-box-session=wrong')" = 401
test "$(tn_code agent-box.example.ts.net:9999 / -H "${tn_cookie}")" = 421
test "$(tn_code dash.agent-box.localhost:8700 /)" = 401
# SSH の転送の入口は、tailnet のホスト名と、tailscale serve が中継したリクエストを拒否する
test "$(gw_code agent-box.example.ts.net:8444 /)" = 421
test "$(gw_code dash.agent-box.localhost:8700 / -H 'X-Forwarded-Host: dash.agent-box.localhost')" = 403
test "$(gw_code dash.agent-box.localhost:8700 '/api/v1/query?query=up' -H 'Sec-Fetch-Site: cross-site' -H 'Sec-Fetch-Mode: cors')" = 403
test "$(gw_code dash.agent-box.localhost:8700 '/api/v1/admin/tsdb/delete_series?match[]=x')" = 404
# 別のオリジンのページからの画面の移動は、画面の入口にだけ許す
test "$(gw_code metrics.agent-box.localhost:8700 /vmui/ -H 'Sec-Fetch-Site: same-site' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document')" = 200
test "$(gw_code metrics.agent-box.localhost:8700 '/api/v1/admin/tsdb/delete_series?match[]=x' -H 'Sec-Fetch-Site: same-site' -H 'Sec-Fetch-Mode: navigate' -H 'Sec-Fetch-Dest: document')" = 403
# 内部用の入口: 指標を返し（ログインの失敗も数える）、Host が 127.0.0.1 か localhost のときだけ答える。失敗はログにも残る
gw_metrics="$(curl -s http://127.0.0.1:8702/metrics)"
grep -qx 'agent_env_gateway_logins_total{result="failure"} 1' <<< "${gw_metrics}"
grep -qE '^agent_env_gateway_rejected_total\{entry="ssh",reason="unknown_host"\} [1-9]' <<< "${gw_metrics}"
test "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: evil.example' http://127.0.0.1:8702/metrics)" = 421
grep -q 'msg="login failed"' /tmp/gateway.log
# VictoriaMetrics がゲートウェイから指標を取得できること（最初の取得まで最大 30 秒）
# VictoriaMetrics がゲートウェイから指標を取得できること
wait_query vm_query 'up{job="gateway"} == 1' '"job":"gateway"'
# 概要ページ（dashboard.html）: どの問い合わせも文法が正しいこと。
# VictoriaMetrics はゲートウェイ経由で、VictoriaLogs の集計は直接問い合わせる（ここで動くゲートウェイは tools.conf のリリースで、
# 中継する経路はリポジトリの版と違うことがある。経路はゲートウェイのテストで確認する）。
# 1 行に 1 つ、問い合わせの URL と問い合わせをタブで区切って書き出す
python3 -c 'import json, re, sys; html = open(sys.argv[1]).read(); m = re.search(r"<script type=\"application/json\" id=\"panels\">(.*?)</script>", html, re.S); print("\n".join(("http://127.0.0.1:9428/select/logsql/stats_query_range\t" + s["logs"]) if "logs" in s else ("http://127.0.0.1:8700/api/v1/query_range\t" + s["expr"]) for sec in json.loads(m.group(1)) for p in sec["panels"] for s in p["series"]))' \
  /src/envs/debian-pc/gateway/web/dashboard.html > /tmp/dash-exprs
test "$(grep -c '/api/v1/' /tmp/dash-exprs)" -ge 10
test "$(grep -c '/select/logsql/' /tmp/dash-exprs)" -ge 5
now="$(date +%s)"
while IFS=$'\t' read -r url q; do
  r="$(curl -s -G -H 'Host: dash.agent-box.localhost:8700' "${url}" --data-urlencode "query=${q}" -d start=$((now - 3600)) -d end="${now}" -d step=60s)"
  jq -e '.status == "success"' <<< "${r}" > /dev/null || { echo "${q}: ${r}"; exit 1; }
done < /tmp/dash-exprs
# Mac のブラウザから接続するためのサービス（systemd は動いていないので、ユニットの検証と、ブラウザの端末の単体起動）
out="$(cd /etc/systemd/system && systemd-analyze verify agent-env-terminal.service agent-env-tmux-viewer.service agent-env-gateway.service 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
test -L /etc/systemd/system/multi-user.target.wants/agent-env-terminal.service
test -L /etc/systemd/system/multi-user.target.wants/agent-env-tmux-viewer.service
test -L /etc/systemd/system/multi-user.target.wants/agent-env-gateway.service
test -x /usr/local/sbin/agent-env-tailnet-serve
test "$(stat -c '%a %U' /etc/agent-env/terminal.env)" = "600 root"
set -a && . /etc/agent-env/terminal.env && set +a
# ユニットの ExecStart をそのまま agent ユーザーで実行する
cmd="$(sed -n 's/^ExecStart=//p' /etc/systemd/system/agent-env-terminal.service)"
(cd /home/agent/work && runuser -u agent -- env TERMINAL_PASSWORD="${TERMINAL_PASSWORD}" bash -c "timeout 60 ${cmd}" &)
for _ in $(seq 30); do curl -s -o /dev/null http://127.0.0.1:7681/ && break; sleep 1; done
test "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:7681/)" = 401
test "$(curl -s -o /dev/null -w '%{http_code}' -u "agent:${TERMINAL_PASSWORD}" http://127.0.0.1:7681/)" = 200
# 画面は、xterm.js を埋め込んだ自作の画面（system/terminal/index.html）
page="$(curl -s -u "agent:${TERMINAL_PASSWORD}" http://127.0.0.1:7681/)"
grep -q 'id="history"' <<< "${page}"
grep -q 'FitAddon' <<< "${page}"
if grep -q '^@@include' <<< "${page}"; then exit 1; fi
# ゲートウェイ経由でも同じ（Basic 認証はそのまま届く）
test "$(gw_code term.agent-box.localhost:8700 /)" = 401
test "$(gw_code term.agent-box.localhost:8700 / -u "agent:${TERMINAL_PASSWORD}")" = 200
# tailnet では、ログインしていれば、ゲートウェイが ttyd の Basic 認証を付ける（WebKit は WebSocket に付けないため）。ログインしていなければ通さない
test "$(tn_code agent-box.example.ts.net:8443 /)" = 401
test "$(tn_code agent-box.example.ts.net:8443 / -u "agent:${TERMINAL_PASSWORD}")" = 401
test "$(tn_code agent-box.example.ts.net:8443 / -H "${tn_cookie}")" = 200
# 端末の内容を読むだけのページ（tmux-viewer）。ユニットの ExecStart をそのまま agent ユーザーで実行し、
# agent の tmux のペインの内容を、ブラウザの端末と同じパスワードで、ゲートウェイ経由で読めること
runuser -u agent -- tmux new-session -d -s ci-view 'echo VIEW_TEST; exec sleep 120'
cmd="$(sed -n 's/^ExecStart=//p' /etc/systemd/system/agent-env-tmux-viewer.service)"
(runuser -u agent -- env TERMINAL_PASSWORD="${TERMINAL_PASSWORD}" bash -c "timeout 60 ${cmd}" &)
for _ in $(seq 30); do curl -s -o /dev/null http://127.0.0.1:7682/view/ && break; sleep 1; done
test "$(gw_code term.agent-box.localhost:8700 /view/)" = 401
test "$(gw_code term.agent-box.localhost:8700 /view/ -u agent:wrong)" = 401
view_get() { curl -s -u "agent:${TERMINAL_PASSWORD}" -H 'Host: term.agent-box.localhost:8700' "http://127.0.0.1:8700$1"; }
pane="$(view_get /view/ | sed -n 's|.*href="\(/view/[0-9]*\)#end">.*<b>ci-view:.*|\1|p')"
test -n "${pane}"
grep -q VIEW_TEST <<< "$(view_get "${pane}")"
test "$(tn_code agent-box.example.ts.net:8443 /view/)" = 401
test "$(tn_code agent-box.example.ts.net:8443 /view/ -H "${tn_cookie}")" = 200
runuser -u agent -- tmux kill-session -t ci-view
# 置いたゲートウェイと tmux-viewer の配布物を記録している（tools.conf が変わったときだけ置き直すため）。ソースから作っていたときの Go は消えている
grep -qx "$(sed -n 's/^GATEWAY_SHA256=//p' /src/envs/debian-pc/tools.conf)" /usr/local/lib/agent-env/agent-env-gateway.sha256
grep -qx "$(sed -n 's/^TMUX_VIEWER_SHA256=//p' /src/envs/debian-pc/tools.conf)" /usr/local/lib/agent-env/agent-env-tmux-viewer.sha256
test ! -e /usr/local/lib/agent-env/go
