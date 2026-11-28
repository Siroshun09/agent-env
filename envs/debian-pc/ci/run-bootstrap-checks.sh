#!/usr/bin/env bash
# Debian 13 コンテナで bootstrap を実行し、続けて指定した検査（check-<名前>.sh）を順に実行する。
# 使い方: run-bootstrap-checks.sh <名前>...   名前: tools github egress monitoring gateway llm apply
# 検査ごとに別のコンテナを使うので、CI では検査をジョブに分けて並列に実行できる（.github/workflows/env-debian-pc.yml）。
# docker デーモンが必要。NET_ADMIN は、LAN への通信を止めるファイアウォール（nftables）を読み込んで確かめるため（コンテナの中だけに効く）
set -euo pipefail

[[ $# -gt 0 ]] || { echo "使い方: $0 <名前>..." >&2; exit 2; }
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

for name in "$@"; do
  [[ -f "${repo_root}/envs/debian-pc/ci/check-${name}.sh" ]] || { echo "検査がありません: ${name}" >&2; exit 2; }
done

# コンテナの中では、リポジトリを /src に読み取り専用で置き、最初の bootstrap のあとに検査を実行する
# shellcheck disable=SC2016 # コンテナの中のシェルで展開する
docker run --rm --cap-add NET_ADMIN -v "${repo_root}:/src:ro" debian:trixie \
  bash -euo pipefail -c '
    /src/envs/debian-pc/bootstrap.sh | tee /tmp/bootstrap.log
    for name in "$@"; do
      echo "::group::check-${name}"
      bash -euo pipefail "/src/envs/debian-pc/ci/check-${name}.sh"
      echo "::endgroup::"
    done
  ' bash "$@"
