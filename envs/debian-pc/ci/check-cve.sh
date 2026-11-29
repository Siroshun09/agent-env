#!/usr/bin/env bash
# 入っている Debian のパッケージを Debian Security Tracker のデータと照らし合わせ、Debian で未修正の CVE をタブ区切りで標準出力に出す。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check cve から呼ばれる）。
# 実機は unattended-upgrades で更新を自動で適用するので、ここでも更新してから調べる。修正済みの CVE は更新で解消されるので出さない。
# 出力の列: 区分 CVE ソースパッケージ 版 説明
#   pending:     未評価、または修正待ち
#   minor:       Debian が軽微と判断し、セキュリティ更新を出さないもの（no-dsa。ポイントリリースで直ることが多い）
#   unimportant: Debian が影響なしと判断したもの
set -euo pipefail

export DEBIAN_FRONTEND=noninteractive
apt-get update -q >&2
apt-get upgrade -y -q >&2

suite="$(sed -n 's/^VERSION_CODENAME=//p' /etc/os-release)"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

dpkg-query -W -f '${source:Package}\t${source:Version}\n' | sort -u > "${tmp}/installed.tsv"
curl -fsSL --retry 3 -o "${tmp}/tracker.json" https://security-tracker.debian.org/tracker/data/json

# データにこの suite が無いと、何も出ずに「脆弱性なし」に見えてしまうので確かめる
if ! jq -e --arg suite "${suite}" '.openssl | any(.[]; .releases[$suite] != null)' "${tmp}/tracker.json" > /dev/null; then
  echo "Security Tracker のデータに ${suite} がありません" >&2
  exit 1
fi

jq -r --arg suite "${suite}" --rawfile installed "${tmp}/installed.tsv" '
  ($installed | split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add) as $pkgs
  | to_entries[] | select($pkgs[.key]) | .key as $src
  | .value | to_entries[] | select(.key | startswith("CVE-"))
  | .value.releases[$suite] as $r | select($r != null and $r.status != "resolved")
  | [ (if $r.urgency == "unimportant" then "unimportant"
       elif $r.nodsa_reason != null then "minor"
       else "pending" end),
      .key, $src, $pkgs[$src],
      (.value.description // "" | gsub("[\t\r\n]+"; " ") | .[0:200]) ]
  | @tsv' "${tmp}/tracker.json" | sort
