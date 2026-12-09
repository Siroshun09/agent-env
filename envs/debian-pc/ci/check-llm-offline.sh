#!/usr/bin/env bash
# 監視が止まっていても、エージェント（Claude Code）はすぐに終わることを確認する。監視のサービスを止めるので、ほかの検査がすべて終わってから実行する。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

# 監視が止まっていても、エージェントはすぐに終わる（pkill -f はこのスクリプト自体に一致するので、プロセス名で止める）
pkill -x victoria-metric
pkill -x victoria-logs
# Claude Code はログインしていないので API は呼べないが、テレメトリの送り先が無くても止まらずに終わる
su - agent -c 'cd ~/work && timeout 60 claude -p hello < /dev/null' > /dev/null 2>&1 || test $? -ne 124
