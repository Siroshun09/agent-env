#!/usr/bin/env bash
# 画面（監視の概要ページとブラウザの端末の画面）が外部から読み込むファイルは、すべて jsDelivr のもので integrity（SRI）付きで、値が正しいこと。
# Renovate は版だけを更新するので、違えば正しい値を表示する（それで画面の HTML を直す）
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
for page in gateway/web/dashboard.html system/terminal/index.html; do
  refs="$(grep -cE '(src|href)="https?://' "${page}")"
  sri="$(grep -oE '(src|href)="https://cdn\.jsdelivr\.net/[^"]+" integrity="sha384-[^"]+"' "${page}")"
  test "$(wc -l <<< "${sri}")" -eq "${refs}" || { echo "${page}: integrity の無い外部のファイルがあります"; exit 1; }
  while read -r ref integrity; do
    url="${ref#*=\"}"; url="${url%\"}"
    want="${integrity#integrity=\"}"; want="${want%\"}"
    got="sha384-$(curl -fsSL "${url}" | openssl dgst -sha384 -binary | base64 -w0)"
    if [ "${got}" != "${want}" ]; then echo "${page}: ${url}: integrity=\"${got}\""; exit 1; fi
  done <<< "${sri}"
done
