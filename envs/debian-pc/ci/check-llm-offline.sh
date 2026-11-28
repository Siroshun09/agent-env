#!/usr/bin/env bash
# 監視が止まっていても、エージェント（local-llm）はすぐに終わることを確認する。監視のサービスを止めるので、ほかの検査がすべて終わってから実行する。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

start_fake_llm
# 監視が止まっていても、エージェントはすぐに終わる（pkill -f はこのスクリプト自体に一致するので、プロセス名で止める）
pkill -x victoria-metric
pkill -x victoria-logs
test "$(su - agent -c 'timeout 30 local-llm -a hello < /dev/null')" = FAKE-ANSWER
stop_fake_llm
