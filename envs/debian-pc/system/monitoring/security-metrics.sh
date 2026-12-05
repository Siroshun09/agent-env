#!/usr/bin/env bash
# セキュリティに関わる状態を、node_exporter が読むファイル（Prometheus の形式）に書く。
# agent-env-security-metrics.timer が 1 分ごとに root で起動する。使い方: security-metrics.sh <出力先>
#   agent_env_reboot_pending_seconds: 再起動待ちになってからの秒数（待っていなければ 0）。
#     /run/reboot-required があるか、実行中のものより新しいカーネルが入っているとき
set -euo pipefail

out="$1"
tmp="$(mktemp "${out}.XXXXXX")"
trap 'rm -f "${tmp}"' EXIT

# 再起動待ちになった時刻（UNIX 時間）。待っていなければ空。
# 時刻はファイルの変更時刻（ctime）を使う。dpkg はパッケージの中の更新時刻（mtime）をそのまま残すので、mtime は導入した時刻にならない
reboot_pending_since() {
  local since="" running newest
  if [[ -e /run/reboot-required ]]; then since="$(stat -c %Z /run/reboot-required)"; fi
  # 実行中より新しいカーネルが入っている（古いものしか残っていないときは待っていない）
  running="$(uname -r)"
  newest="$( (find /boot -maxdepth 1 -name 'vmlinuz-*' -printf '%f\n' 2>/dev/null | sed 's/^vmlinuz-//'; echo "${running}") | sort -V | tail -n 1)"
  if [[ "${newest}" != "${running}" ]]; then
    local t
    t="$(stat -c %Z "/boot/vmlinuz-${newest}")"
    if [[ -z "${since}" || "${t}" -lt "${since}" ]]; then since="${t}"; fi
  fi
  echo "${since}"
}

{
  since="$(reboot_pending_since)"
  pending=0
  if [[ -n "${since}" ]]; then pending=$(( $(date +%s) - since )); fi
  echo "# HELP agent_env_reboot_pending_seconds Seconds since a reboot became pending (0 if none)."
  echo "# TYPE agent_env_reboot_pending_seconds gauge"
  echo "agent_env_reboot_pending_seconds ${pending}"
} > "${tmp}"

chmod 0644 "${tmp}"
mv "${tmp}" "${out}"
