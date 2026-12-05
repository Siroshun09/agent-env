#!/usr/bin/env bash
# ローカル LLM に依頼するコマンド（local-llm）と、それを使う定期実行の処理、Codex・Claude Code のテレメトリが監視に届くことを確認する（サービスは monitoring-up が起動している）（llama-server は偽物に差し替える）。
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
wait_query vm_query 'codex_api_request_total' '"model":"qwen4-35b-a3b"' 30
# Claude Code: ログインしていないので API は呼べないが、起動時のイベントが届くこと
su - agent -c 'cd ~/work && timeout 60 claude -p hello < /dev/null' > /tmp/claude.out 2>&1 || true
wait_query vl_query 'service.name:claude-code' '"service.name":"claude-code"' 30 || { cat /tmp/claude.out; exit 1; }
# 定期実行（automations/anthropic-blog）: ユニットの ExecStart を agent ユーザーで実行する（送り先は偽の Discord、記事は実際のサイト）。
# 送り先が無ければ何もしない。初回は今ある記事を記録するだけで送らない。記録に無い記事があれば、要約して送る
(python3 "$(dirname "${BASH_SOURCE[0]}")/fake-discord.py" 18091 /tmp/automation-discord.jsonl &)
install -d -o agent /tmp/automation-state
run_automation() {
  local cmd
  cmd="$(sed -n 's/^ExecStart=//p' /etc/systemd/system/agent-env-automation@.service)"
  (cd /home/agent/work && runuser -u agent -- env STATE_DIRECTORY=/tmp/automation-state "$@" "${cmd//%i/anthropic-blog}")
}
run_automation | grep -q "何もしません"
test ! -e /tmp/automation-state/seen.txt
run_automation DISCORD_WEBHOOK_URL=http://127.0.0.1:18091/webhook
test "$(grep -c '^https://www.anthropic.com/news/' /tmp/automation-state/seen.txt)" -gt 10
test "$(grep -c '^https://claude.com/resources/articles/' /tmp/automation-state/seen.txt)" -gt 10
test ! -e /tmp/automation-discord.jsonl
newest="$(tail -n 1 /tmp/automation-state/seen.txt)"
sed -i '$d' /tmp/automation-state/seen.txt
run_automation DISCORD_WEBHOOK_URL=http://127.0.0.1:18091/webhook \
  DISCORD_TAGS='anthropic-news=101,anthropic-research=102 claude-blog=103'
# フォーラムに投稿（スレッド）を作り、そのスレッドに詳しい要約を送る。偽の LLM の出力は形式どおりでないので、全体を要約とする。
# 偽の LLM は記事の本文をそのまま返すので、詳しい要約は 1 通の上限（2000 字）を超え、複数のメッセージに分かれる
# 記事の種類のタグ（DISCORD_TAGS）が付く
case "${newest}" in
  https://www.anthropic.com/news/*) tag=101 ;;
  https://www.anthropic.com/research/*) tag=102 ;;
  *) tag=103 ;;
esac
jq -se --arg url "${newest}" --arg tag "${tag}" '
  length > 2
  and (.[0] | .thread_name != "" and .embeds[0].url == $url and .embeds[0].fields[0].name == "要約"
    and (.embeds[0].fields[0].value | startswith("FAKE-ANSWER ")) and ._query == {wait: "true"}
    and .applied_tags == [$tag])
  and (.[1].content | startswith("FAKE-ANSWER "))
  and all(.[1:][]; ._query == {wait: "true", thread_id: "thread-1"} and (.content | length) <= 2000)
  and all(.[]; .allowed_mentions.parse == [])' /tmp/automation-discord.jsonl > /dev/null
test "$(tail -n 1 /tmp/automation-state/seen.txt)" = "${newest}"
# LLM の出力を、タイトルの日本語訳、短い要約、詳しい要約に分けること。詳しい要約は、なるべくセクションの前で 2000 字以内に分けること。
# 重要度は、形式どおりのときだけ付けること。タグの指定（DISCORD_TAGS）の書き間違いは失敗にすること
python3 -I - /src/automations/anthropic-blog/run <<'PY'
import importlib.machinery, sys, types
sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("run", sys.argv[1])
run = types.ModuleType("run")
loader.exec_module(run)
out = "タイトル: 訳\n要約: 短い要約。\n重要度: 高\n重要度の理由: 理由。\n詳細:\n## 背景\n文。\n"
assert run.parse_summary(out) == run.Summary("訳", "短い要約。", "## 背景\n文。", "高", "理由。")
# 重要度が形式どおりでなければ、重要度だけを付けない
assert run.parse_summary(out.replace("重要度: 高", "重要度: とても高い")) == run.Summary("訳", "短い要約。", "## 背景\n文。")
assert run.parse_summary("形式外の出力") == run.Summary("", "形式外の出力", "形式外の出力")
assert run.split_message("## A\naa\n## B\nbb", limit=10) == ["## A\naa", "## B\nbb"]
assert run.split_message("## A\na\n## B\nb", limit=20) == ["## A\na\n## B\nb"]
assert run.split_message("x" * 25, limit=10) == ["x" * 10, "x" * 10, "x" * 5]
assert run.parse_tags("") == {}
assert run.parse_tags("claude-blog=1 importance-high=2") == {"claude-blog": "1", "importance-high": "2"}
for bad in ["news=1", "anthropic-news=abc", "anthropic-news", "importance-urgent=1"]:
    try:
        run.parse_tags(bad)
        raise AssertionError(bad)
    except ValueError:
        pass
assert run.kind_of("https://claude.com/resources/articles/x") == "claude-blog"
PY
stop_fake_llm
