#!/usr/bin/env bash
# 監視の概要ページ（dashboard.html）が外部から読み込むファイルは、すべて integrity（SRI）付きで、値が正しいこと。
# Renovate は版だけを更新するので、違えば正しい値を表示する（それで dashboard.html を直す）
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../gateway/web"
sri="$(mktemp)"
test "$(grep -cE '(src|href)="https?://' dashboard.html)" -eq 2
grep -oE '(src|href)="https://cdn\.jsdelivr\.net/[^"]+" integrity="sha384-[^"]+"' dashboard.html > "${sri}"
test "$(wc -l < "${sri}")" -eq 2
while read -r ref integrity; do
  url="${ref#*=\"}"; url="${url%\"}"
  want="${integrity#integrity=\"}"; want="${want%\"}"
  got="sha384-$(curl -fsSL "${url}" | openssl dgst -sha384 -binary | base64 -w0)"
  if [ "${got}" != "${want}" ]; then echo "${url}: integrity=\"${got}\""; exit 1; fi
done < "${sri}"
