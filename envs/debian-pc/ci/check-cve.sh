#!/usr/bin/env bash
# 入っている Debian のパッケージを Debian Security Tracker のデータと照らし合わせ、Debian で未修正の CVE をタブ区切りで標準出力に出す。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check cve から呼ばれる）。
# 実機は unattended-upgrades で更新を自動で適用するので、ここでも更新してから調べる。修正済みの CVE は更新で解消されるので出さない。
# 出力の列: 区分 CVE ソースパッケージ 版 CVSS KEV 説明
#   区分:
#     pending:     未評価、または修正待ち
#     minor:       Debian が軽微と判断し、セキュリティ更新を出さないもの（no-dsa。ポイントリリースで直ることが多い）
#     unimportant: Debian が影響なしと判断したもの
#   CVSS: 深刻度と基本値（例: HIGH 7.5）。CVE の記録（CVEProject/cvelistV5）の採番機関の値、無ければ CISA が付けた値。無ければ空
#   KEV:  CISA が悪用を確認した（Known Exploited Vulnerabilities に載っている）なら KEV、それ以外は空
#   CVSS と KEV は unimportant 以外だけ調べる。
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

jq -c --arg suite "${suite}" --rawfile installed "${tmp}/installed.tsv" '
  ($installed | split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add) as $pkgs
  | to_entries[] | select($pkgs[.key]) | .key as $src
  | .value | to_entries[] | select(.key | startswith("CVE-"))
  | .value.releases[$suite] as $r | select($r != null and $r.status != "resolved")
  | { cat: (if $r.urgency == "unimportant" then "unimportant"
            elif $r.nodsa_reason != null then "minor"
            else "pending" end),
      cve: .key, src: $src, ver: $pkgs[$src],
      desc: (.value.description // "" | gsub("[\t\r\n]+"; " ") | .[0:200]) }' "${tmp}/tracker.json" > "${tmp}/rows.jsonl"

# CVE の記録を並列で取ってくる（cves/<年>/<番号を 1000 で割った値>xxx/<CVE>.json）。
# 公開されたばかりの CVE はまだ無く 404 になるので、取れなかったものは飛ばす
mkdir "${tmp}/records"
jq -r --arg dir "${tmp}/records" '
  select(.cat != "unimportant") | .cve | split("-") as [$_, $year, $num]
  | "url = \"https://raw.githubusercontent.com/CVEProject/cvelistV5/main/cves/\($year)/\($num | tonumber / 1000 | floor)xxx/\(.).json\"",
    "output = \"\($dir)/\(.).json\""' "${tmp}/rows.jsonl" > "${tmp}/records.curl"
curl -s --fail --retry 3 --parallel --parallel-max 8 -K "${tmp}/records.curl" || true

# 1 件も取れないときは取得元の障害なので、CVSS が空の一覧を出さずに止める
if [[ -s "${tmp}/records.curl" ]] && [[ -z "$(ls -A "${tmp}/records")" ]]; then
  echo "CVE の記録を取得できません" >&2
  exit 1
fi

# CVE ごとの CVSS（3.1、3.0、4.0 の順に探し、同じ版なら採番機関の値を使う）と KEV
find "${tmp}/records" -name '*.json' -exec cat {} + | jq -n '
  [ inputs | [.containers.cna, (.containers.adp // [])[]] as $c
    | ($c | map(.metrics // [] | .[])) as $m
    | { key: .cveMetadata.cveId,
        value: {
          cvss: ([$m[].cvssV3_1, $m[].cvssV3_0, $m[].cvssV4_0 | values] | first
                 | if . then "\(.baseSeverity) \(.baseScore | tostring | if test("[.]") then . else . + ".0" end)" else "" end),
          kev: (if any($m[]; .other.type? == "kev") then "KEV" else "" end) } } ]
  | from_entries' > "${tmp}/scores.json"

jq -r --slurpfile scores "${tmp}/scores.json" '
  $scores[0][.cve] as $s
  | [.cat, .cve, .src, .ver, ($s.cvss // ""), ($s.kev // ""), .desc] | @tsv' "${tmp}/rows.jsonl" | sort
