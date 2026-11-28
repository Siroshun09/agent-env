#!/usr/bin/env bash
# ローカル LLM に依頼するコマンド（local-llm）と、Codex・Claude Code のテレメトリが監視に届くことを確認する（llama-server は偽物に差し替える）。
# Debian 13 コンテナ内で root として実行する（run-bootstrap-checks.sh が bootstrap の後に呼ぶ）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

mon_init
run_unit agent-env-victoriametrics.service
run_unit agent-env-victorialogs.service
wait_url http://127.0.0.1:8428/health http://127.0.0.1:9428/health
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
wait_query vl_query '_msg:codex.user_prompt' '"prompt"' 30
vl_query '_msg:codex.user_prompt' '"prompt":"[REDACTED]"'
if vl_query '*' secret-prompt; then exit 1; fi
wait_query vm_query 'codex_api_request_total' '"model":"qwen3.6-35b-a3b"' 30
# Claude Code: ログインしていないので API は呼べないが、起動時のイベントが届くこと
su - agent -c 'cd ~/work && timeout 60 claude -p hello < /dev/null' > /tmp/claude.out 2>&1 || true
wait_query vl_query 'service.name:claude-code' '"service.name":"claude-code"' 30 || { cat /tmp/claude.out; exit 1; }
# 監視が止まっていても、エージェントはすぐに終わる（pkill -f はこのスクリプト自体に一致するので、プロセス名で止める）
pkill -x victoria-metric
pkill -x victoria-logs
test "$(su - agent -c 'timeout 30 local-llm -a hello < /dev/null')" = FAKE-ANSWER
kill "$(cat /tmp/fake-llm.pid)"
