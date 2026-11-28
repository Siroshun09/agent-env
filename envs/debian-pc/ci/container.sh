#!/usr/bin/env bash
# bootstrap のテスト用の Debian 13 コンテナを操作する。コンテナは 1 つで、検査はその中で（同時にも）実行できる。docker デーモンが必要。
# 使い方:
#   container.sh up              コンテナを起動し、bootstrap を実行する
#   container.sh check <名前>... 検査（check-<名前>.sh）を順に実行する。コンテナの中で root として実行する
# AGENT_ENV_FAST_DPKG=1 は、bootstrap.sh が dpkg の fsync を省く（コンテナなので電源断を気にしなくてよい）。
# NET_ADMIN は、LAN への通信を止めるファイアウォール（nftables）を読み込んで確かめるため（コンテナの中だけに効く）
set -euo pipefail

NAME=agent-env-ci
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

case "${1:-}" in
  up)
    docker run -d --name "${NAME}" --cap-add NET_ADMIN -e AGENT_ENV_FAST_DPKG=1 -v "${repo_root}:/src:ro" debian:trixie sleep infinity > /dev/null
    docker exec "${NAME}" bash -euo pipefail -c '/src/envs/debian-pc/bootstrap.sh | tee /tmp/bootstrap.log'
    ;;
  check)
    shift
    [[ $# -gt 0 ]] || { echo "使い方: $0 check <名前>..." >&2; exit 2; }
    for name in "$@"; do
      [[ -f "${repo_root}/envs/debian-pc/ci/check-${name}.sh" ]] || { echo "検査がありません: ${name}" >&2; exit 2; }
      # AGENT_ENV_CI_TRACE=1 なら、実行したコマンドを時刻付きで表示する（検査のどこに時間がかかっているかを調べる）
      if [[ "${AGENT_ENV_CI_TRACE:-}" == 1 ]]; then
        docker exec -e 'PS4=+ ${EPOCHREALTIME} ' "${NAME}" bash -euxo pipefail "/src/envs/debian-pc/ci/check-${name}.sh"
      else
        docker exec "${NAME}" bash -euo pipefail "/src/envs/debian-pc/ci/check-${name}.sh"
      fi
    done
    ;;
  *)
    echo "使い方: $0 up | check <名前>..." >&2
    exit 2
    ;;
esac
