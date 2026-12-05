#!/usr/bin/env bash
# bootstrap のテスト用の Debian 13 コンテナを操作する。コンテナは 1 つで、検査はその中で（同時にも）実行できる。docker デーモンが必要。
# 使い方:
#   container.sh up              コンテナを起動し、bootstrap を実行する
#   container.sh check <名前>... 検査（check-<名前>.sh）を順に実行する。コンテナの中で root として実行する
# NET_ADMIN は、LAN への通信を止めるファイアウォール（nftables）を読み込んで確かめるため（コンテナの中だけに効く）。
# docker は root 以外も 1024 番未満のポートで待ち受けられるようにするので、Debian の既定（1024）に戻す。
# 環境変数 APT_CACHE_DIR にディレクトリを指定すると、apt がダウンロードしたパッケージ（.deb）をそこから使い、bootstrap の後にそこへ書き戻す
# （CI では actions/cache で次の実行に引き継ぐ）
set -euo pipefail

NAME=agent-env-ci
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

case "${1:-}" in
  up)
    docker run -d --name "${NAME}" --cap-add NET_ADMIN --sysctl net.ipv4.ip_unprivileged_port_start=1024 -v "${repo_root}:/src:ro" debian:trixie sleep infinity > /dev/null
    # 使い捨てのコンテナなので、dpkg がファイルを書くたびにディスクへの書き出しを待たない
    docker exec "${NAME}" sh -c 'echo force-unsafe-io > /etc/dpkg/dpkg.cfg.d/ci-unsafe-io'
    if [[ -n "${APT_CACHE_DIR:-}" ]]; then
      # Docker の Debian のイメージは、ダウンロードしたパッケージを消す設定を持つので外す
      docker exec "${NAME}" rm /etc/apt/apt.conf.d/docker-clean
      mkdir -p "${APT_CACHE_DIR}"
      tar -C "${APT_CACHE_DIR}" -c . | docker exec -i "${NAME}" sh -c 'mkdir -p /var/cache/apt/archives && tar -C /var/cache/apt/archives -x'
    fi
    docker exec "${NAME}" bash -euo pipefail -c '/src/envs/debian-pc/bootstrap.sh | tee /tmp/bootstrap.log'
    if [[ -n "${APT_CACHE_DIR:-}" ]]; then
      # もうダウンロードできない古い版を消してから書き戻す
      rm -rf "${APT_CACHE_DIR}" && mkdir -p "${APT_CACHE_DIR}"
      docker exec "${NAME}" sh -c 'apt-get autoclean -qq && cd /var/cache/apt/archives && tar -c ./*.deb' | tar -C "${APT_CACHE_DIR}" -x
    fi
    ;;
  check)
    shift
    [[ $# -gt 0 ]] || { echo "使い方: $0 check <名前>..." >&2; exit 2; }
    for name in "$@"; do
      [[ -f "${repo_root}/envs/debian-pc/ci/check-${name}.sh" ]] || { echo "検査がありません: ${name}" >&2; exit 2; }
      docker exec "${NAME}" bash -euo pipefail "/src/envs/debian-pc/ci/check-${name}.sh"
    done
    ;;
  *)
    echo "使い方: $0 up | check <名前>..." >&2
    exit 2
    ;;
esac
