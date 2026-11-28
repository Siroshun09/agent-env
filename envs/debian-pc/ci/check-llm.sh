#!/usr/bin/env bash
# ローカル LLM に依頼するコマンド（local-llm）と、Codex・Claude Code のテレメトリが監視に届くことを確認する（サービスは monitoring-up が起動している）（llama-server は偽物に差し替える）。
# Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

# 偽の llama-server を立てる。local-llm（Chat Completions）は応答だけを表示し、標準入力を付けて送ること。
# local-llm -a（Codex、Responses API）は応答だけを表示し、利用状況が届き、プロンプトは伏せられること
start_fake_llm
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
stop_fake_llm
