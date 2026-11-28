#!/usr/bin/env bash
# 監視・ゲートウェイ・ローカル LLM・ブラウザの端末のサービスを、ユニットの ExecStart で起動して確認する。
# Debian 13 コンテナ内で root として実行する（run-bootstrap-checks.sh が bootstrap の後に呼ぶ）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail


# 監視: tools.conf のバージョンが入り、ユニットが正しく、どれも外部と通信できない設定であること
bash -c 'source /src/envs/debian-pc/tools.conf
  /usr/local/bin/node_exporter --version 2>&1 | grep -q "version ${NODE_EXPORTER_VERSION#v} "
  /usr/local/bin/victoria-metrics -version | grep -q -- "-tags-${VICTORIA_METRICS_VERSION}-"
  /usr/local/bin/victoria-logs -version | grep -q -- "-tags-${VICTORIA_LOGS_VERSION}-"'
grep -q "NVIDIA の GPU が無いので、GPU の指標は取りません" /tmp/bootstrap.log
mon_units=(agent-env-victoriametrics.service agent-env-victorialogs.service agent-env-node-exporter.service)
for u in "${mon_units[@]}"; do
  test -L "/etc/systemd/system/multi-user.target.wants/${u}"
  grep -qx 'IPAddressDeny=any' "/etc/systemd/system/${u}"
done
grep -qx 'PrivateNetwork=yes' /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.service
sed 's|^ExecStart=/usr/local/libexec/agent-env/gpu-metrics.sh |ExecStart=/src/envs/debian-pc/system/monitoring/gpu-metrics.sh |' \
  /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.service > /tmp/agent-env-gpu-metrics.service
cp /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.timer /tmp/
out="$(cd /etc/systemd/system && systemd-analyze verify "${mon_units[@]}" /tmp/agent-env-gpu-metrics.service /tmp/agent-env-gpu-metrics.timer 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
test "$(stat -c '%a %U' /etc/agent-env/monitoring-admin.key)" = "600 root"
key="$(cat /etc/agent-env/monitoring-admin.key)"
test "${#key}" = 64
# llama-server の指標を取るモデルと、llama-models.ini のモデルが一致すること。llama-server は指標を提供すること
test "$(sed -n 's/.*labels: {model: \(.*\)}$/\1/p' /etc/agent-env/monitoring/scrape.yml | sort)" = \
  "$(sed -n 's/^\[\(.*\)\]$/\1/p' /src/envs/debian-pc/system/llama-models.ini | sort)"
grep -q -- ' --metrics$' /src/envs/debian-pc/system/agent-env-llama.service
# GPU の指標（nvidia-smi は偽物に差し替える）
fake="$(mktemp -d)"
printf '#!/bin/sh\necho "0, Fake GPU, 37, 12, 6123, 8151, 45.67, 52, [N/A], 2610"\n' > "${fake}/nvidia-smi"
chmod +x "${fake}/nvidia-smi"
PATH="${fake}:${PATH}" /src/envs/debian-pc/system/monitoring/gpu-metrics.sh /var/lib/agent-env/node-exporter/gpu.prom
grep -qx 'gpu_up 1' /var/lib/agent-env/node-exporter/gpu.prom
grep -qx 'gpu_memory_used_bytes{gpu="0",name="Fake GPU"} 6420430848' /var/lib/agent-env/node-exporter/gpu.prom
if grep -q '^gpu_fan_percent' /var/lib/agent-env/node-exporter/gpu.prom; then exit 1; fi
# systemd の代わりに、ユニットの ExecStart をそのまま nobody で実行する（%S と %d は一時ディレクトリに置き換える）
mkdir -p /tmp/mon/state /tmp/mon/cred && cp /etc/agent-env/monitoring-admin.key /tmp/mon/cred/admin-key && chown -R nobody /tmp/mon
run_unit() {
  local cmd
  cmd="$(sed -n '/^ExecStart=/,/[^\\]$/p' "/etc/systemd/system/$1" | sed -e 's/^ExecStart=//' -e 's/\\$//' | tr '\n' ' ')"
  cmd="${cmd//%S/\/tmp\/mon\/state}"
  cmd="${cmd//%d/\/tmp\/mon\/cred}"
  (setpriv --reuid=nobody --regid=nogroup --clear-groups bash -c "exec ${cmd}" > "/tmp/mon/$1.log" 2>&1 &)
}
for u in "${mon_units[@]}"; do run_unit "${u}"; done
for url in http://127.0.0.1:8428/health http://127.0.0.1:9428/health http://127.0.0.1:9100/metrics; do
  for _ in $(seq 30); do curl -sf -o /dev/null "${url}" && break; sleep 1; done
  curl -sf -o /dev/null "${url}" || { tail -n 20 /tmp/mon/*.log; exit 1; }
done
# （curl … | grep -q だと、grep が先に終わったときに curl が失敗し、pipefail で失敗になるので、変数に受けてから調べる）
metrics="$(curl -s http://127.0.0.1:9100/metrics)"
grep -q '^gpu_up 1$' <<< "${metrics}"
grep -q '^node_filesystem_avail_bytes{' <<< "${metrics}"
# VictoriaMetrics が node_exporter から取得できること（最初の取得まで最大 30 秒）
# vm_query <問い合わせ> <含むべき文字列>
vm_query() { local r; r="$(curl -s http://127.0.0.1:8428/api/v1/query --data-urlencode "query=$1")"; grep -qF -- "$2" <<< "${r}"; }
for _ in $(seq 60); do vm_query 'up{job="node"} == 1' '"job":"node"' && break; sleep 1; done
vm_query 'up{job="node"} == 1' '"job":"node"'
# ゲートウェイ（ユニットの ExecStart をそのまま nobody で実行する。TAILNET_HOST は agent-env-tailnet-serve が書く値の例）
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
for _ in $(seq 60); do vm_query 'up{job="gateway"} == 1' '"job":"gateway"' && break; sleep 1; done
vm_query 'up{job="gateway"} == 1' '"job":"gateway"'
# 概要ページ（dashboard.html）: どの問い合わせも文法が正しいこと（ゲートウェイ経由で問い合わせる）
python3 -c 'import json, re, sys; html = open(sys.argv[1]).read(); m = re.search(r"<script type=\"application/json\" id=\"panels\">(.*?)</script>", html, re.S); print("\n".join(s["expr"] for sec in json.loads(m.group(1)) for p in sec["panels"] for s in p["series"]))' \
  /src/envs/debian-pc/gateway/web/dashboard.html > /tmp/dash-exprs
test "$(wc -l < /tmp/dash-exprs)" -ge 10
while IFS= read -r q; do
  r="$(curl -s -G -H 'Host: dash.agent-box.localhost:8700' http://127.0.0.1:8700/api/v1/query_range --data-urlencode "query=${q}" -d start=-1h -d step=30s)"
  jq -e '.status == "success"' <<< "${r}" > /dev/null || { echo "${q}: ${r}"; exit 1; }
done < /tmp/dash-exprs
# 削除などの管理用 API は鍵が必要
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST 'http://127.0.0.1:8428/api/v1/admin/tsdb/delete_series?match[]=x')" = 401
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:8428/api/v1/admin/tsdb/delete_series?match[]=x&authKey=${key}")" = 204
test "$(curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1:8428/debug/pprof/')" = 401
test "$(curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1:9428/delete/run_task?filter=x')" = 401
# 偽の llama-server を立てる。local-llm（Chat Completions）は応答だけを表示し、標準入力を付けて送ること。
# local-llm -a（Codex、Responses API）は応答だけを表示し、利用状況が届き、プロンプトは伏せられること
cat > /tmp/fake-llm.py <<'PY'
import http.server, json
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        b = json.dumps({"object": "list", "data": [{"id": "qwen3.6-35b-a3b", "object": "model"}]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        if self.path == "/v1/chat/completions":
            text = json.loads(body)["messages"][0]["content"][0]["text"]
            b = json.dumps({"choices": [{"message": {"role": "assistant", "content": "FAKE-ANSWER " + text.replace("\n", " ")}}]}).encode()
            self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            return
        self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
        for t, d in [("response.created", {"response": {"id": "r"}}),
                     ("response.output_item.done", {"item": {"type": "message", "role": "assistant", "id": "m", "content": [{"type": "output_text", "text": "FAKE-ANSWER"}]}}),
                     ("response.completed", {"response": {"id": "r", "usage": {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}}})]:
            d["type"] = t; self.wfile.write(f"event: {t}\ndata: {json.dumps(d)}\n\n".encode())
http.server.ThreadingHTTPServer(("127.0.0.1", 8080), H).serve_forever()
PY
(python3 /tmp/fake-llm.py & echo $! > /tmp/fake-llm.pid)
for _ in $(seq 30); do curl -sf -o /dev/null http://127.0.0.1:8080/models && break; sleep 1; done
test "$(su - agent -c 'local-llm hello < /dev/null')" = "FAKE-ANSWER hello"
test "$(su - agent -c 'echo input | local-llm hello')" = "FAKE-ANSWER hello  <stdin> input </stdin>"
test "$(su - agent -c 'local-llm -a secret-prompt < /dev/null')" = FAKE-ANSWER
# vl_query <問い合わせ> <含むべき文字列>
vl_query() { local r; r="$(curl -s http://127.0.0.1:9428/select/logsql/query --data-urlencode "query=$1")"; grep -qF -- "$2" <<< "${r}"; }
for _ in $(seq 30); do vl_query '_msg:codex.user_prompt' '"prompt"' && break; sleep 1; done
vl_query '_msg:codex.user_prompt' '"prompt":"[REDACTED]"'
if vl_query '*' secret-prompt; then exit 1; fi
for _ in $(seq 30); do vm_query 'codex_api_request_total' '"model":"qwen3.6-35b-a3b"' && break; sleep 1; done
vm_query 'codex_api_request_total' '"model":"qwen3.6-35b-a3b"'
# Claude Code: ログインしていないので API は呼べないが、起動時のイベントが届くこと
su - agent -c 'cd ~/work && timeout 60 claude -p hello < /dev/null' > /tmp/claude.out 2>&1 || true
for _ in $(seq 30); do vl_query 'service.name:claude-code' '"service.name":"claude-code"' && break; sleep 1; done
vl_query 'service.name:claude-code' '"service.name":"claude-code"' || { cat /tmp/claude.out; exit 1; }
# 監視が止まっていても、エージェントはすぐに終わる（pkill -f はこのスクリプト自体に一致するので、プロセス名で止める）
pkill -x victoria-metric
pkill -x victoria-logs
test "$(su - agent -c 'timeout 30 local-llm -a hello < /dev/null')" = FAKE-ANSWER
pkill -x node_exporter
kill "$(cat /tmp/fake-llm.pid)"

# Mac のブラウザから接続するためのサービス（systemd は動いていないので、ユニットの検証と、ブラウザの端末の単体起動）
out="$(cd /etc/systemd/system && systemd-analyze verify agent-env-terminal.service agent-env-gateway.service 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
test -L /etc/systemd/system/multi-user.target.wants/agent-env-terminal.service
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
# ゲートウェイ経由でも同じ（Basic 認証はそのまま届く）
test "$(gw_code term.agent-box.localhost:8700 /)" = 401
test "$(gw_code term.agent-box.localhost:8700 / -u "agent:${TERMINAL_PASSWORD}")" = 200
# tailnet では、ログインに加えて、ttyd 自身もパスワードを求める
test "$(tn_code agent-box.example.ts.net:8443 / -H "${tn_cookie}")" = 401
test "$(tn_code agent-box.example.ts.net:8443 / -H "${tn_cookie}" -u "agent:${TERMINAL_PASSWORD}")" = 200
# ビルドに使った Go を記録している（Go かソースが変わったときだけビルドし直すため）
grep -q "^$(sed -n 's/^GO_SHA256=//p' /src/envs/debian-pc/tools.conf) " /usr/local/lib/agent-env/agent-env-gateway.stamp
