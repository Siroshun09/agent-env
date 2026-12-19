#!/usr/bin/env bash
# この PC で動かせそうな新しいローカル LLM（GGUF）を、Hugging Face で機械的に探す。
# PC で実行する（envs/debian-pc/find-local-llm.sh）。結果は環境の 1 行と候補の表（Markdown）を標準出力に書く。
#
# 候補の選び方:
#   - AUTHORS が直近 DAYS 日に公開した GGUF のリポジトリ（文章か画像からの文章の生成）を取る
#   - 量子化は QUANTS の順で最初に見つかったものを使い、分割されたファイルの合計を大きさとする
#   - 元のモデル（base_model）ごとに、量子化が QUANTS の前のほうで、ダウンロード数が多いリポジトリを 1 つ残す
#   - 導入できるかは、大きさに 1 割の余裕を足したものが VRAM と、VRAM＋メモリ−RESERVE_GIB に収まるかで判定する
#   - アーキテクチャは、今の llama.cpp の版のソース（src/llama-arch.cpp）に名前があるかで確認する
#
# --replace を付けると、今使っているモデルの代わりになりそうなものだけを表示する。
# 使用中のモデルより後に公開された MoE のモデル（名前に有効パラメータ A<数>B がある）で、メモリとディスクに収まるもの。
# llama.cpp の更新が必要なものも含める。候補ごとに、使用中のモデルとの比較（有効パラメータの比と、
# 元のモデルのページからローカル LLM が抜き出したベンチマークなどの事実）も表示する
set -euo pipefail

replace=false
case "${1:-}" in
  "") ;;
  --replace) replace=true ;;
  *)
    echo "usage: $0 [--replace]" >&2
    exit 2
    ;;
esac

DAYS="${DAYS:-60}"
PER_AUTHOR=30
# 主要なモデルを量子化して配布している所だけを見る（個人の派生モデルや、出所の分からないファイルを避ける）
AUTHORS="unsloth ggml-org lmstudio-community"
RESERVE_GIB="${RESERVE_GIB:-16}" # OS・エージェント・ビルドに残すメモリ
QUANTS='["UD-Q4_K_XL","Q4_K_M","UD-Q4_K_M","MXFP4","Q4_K_S","IQ4_XS","Q4_0"]'
MODELS_DIR=/var/lib/llama/models
# 今使っているモデルの判定に使う（リポジトリの中の設定）
TOOLS_CONF="$(dirname "$0")/tools.conf"

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# --- 環境（実行時に取る） ---
vram_mib=0
gpu=none
if command -v nvidia-smi > /dev/null; then
  IFS=, read -r gpu vram_mib < <(nvidia-smi --query-gpu=name,memory.total --format=csv,noheader,nounits | head -1)
  vram_mib="${vram_mib// /}"
fi
ram_bytes="$(free -b | awk '/^Mem:/ {print $2}')"
disk_dir="${MODELS_DIR}"
[[ -d "${disk_dir}" ]] || disk_dir=/
disk_bytes="$(df -B1 --output=avail "${disk_dir}" | tail -1)"
llama_version=""
if [[ -e /opt/llama.cpp/current ]]; then
  llama_version="$(basename "$(readlink -f /opt/llama.cpp/current)")"
fi

jq -n --arg gpu "${gpu}" --argjson vram_mib "${vram_mib}" --argjson ram "${ram_bytes}" \
  --argjson disk "${disk_bytes}" --arg disk_dir "${disk_dir}" --arg llama "${llama_version}" \
  --argjson reserve "${RESERVE_GIB}" '
  def gib: . / 1073741824 * 10 | round / 10;
  {environment: {
    gpu: $gpu, vram_gib: ($vram_mib * 1048576 | gib), ram_gib: ($ram | gib),
    reserve_gib: $reserve, disk_free_gib: ($disk | gib), disk_dir: $disk_dir,
    llama_cpp: (if $llama == "" then "not installed" else $llama end)
  }}' > "${tmp}/env.json"
if [[ "${gpu}" == none || -z "${llama_version}" ]]; then
  echo "この PC には GPU か llama.cpp がありません。ローカル LLM を動かしている PC で実行してください" >&2
  exit 1
fi

# --- 候補 ---
for author in ${AUTHORS}; do
  curl -sSfg --retry 3 "https://huggingface.co/api/models?author=${author}&filter=gguf&sort=createdAt&direction=-1&limit=${PER_AUTHOR}&expand[]=gguf&expand[]=createdAt&expand[]=cardData&expand[]=downloads&expand[]=pipeline_tag"
done | jq -sc --arg since "$(date -u -d "${DAYS} days ago" +%F)" '
  add
  | map(select(.createdAt[:10] >= $since and (.pipeline_tag // "text-generation" | IN("text-generation", "image-text-to-text"))))
  | map(.id as $id | {id, created: .createdAt[:10], downloads, arch: .gguf.architecture, license: .cardData.license,
                     base: ([.cardData.base_model] | flatten | .[0] // $id)})
  | .[]' > "${tmp}/repos.jsonl"

# リポジトリごとのファイルの一覧（大きさ付き）
jq -r '"url = \"https://huggingface.co/api/models/\(.id)/tree/main?recursive=true\"\noutput = \"\(.id | gsub("/"; "__")).json\""' \
  "${tmp}/repos.jsonl" > "${tmp}/curl.conf"
mkdir "${tmp}/trees"
(cd "${tmp}/trees" && curl -s --fail --retry 3 --parallel --parallel-max 8 -K "${tmp}/curl.conf") || true

arches=""
if [[ -n "${llama_version}" ]]; then
  arches="$(curl -sSf --retry 3 "https://raw.githubusercontent.com/ggml-org/llama.cpp/${llama_version}/src/llama-arch.cpp" |
    grep -oE '\{ *LLM_ARCH_[A-Z0-9_]+, *"[^"]+"' | grep -oE '"[^"]+"' | tr -d '"' | paste -sd,)"
fi

while read -r repo; do
  tree="${tmp}/trees/$(jq -r '.id | gsub("/"; "__")' <<< "${repo}").json"
  [[ -s "${tree}" ]] || continue
  jq -c --argjson repo "${repo}" --argjson quants "${QUANTS}" --slurpfile env "${tmp}/env.json" --arg arches "${arches}" \
    --rawfile tools_conf "${TOOLS_CONF}" '
    def gib: . / 1073741824 * 10 | round / 10;
    $env[0].environment as $e
    | [.[] | select(.type == "file" and (.path | endswith(".gguf")))
           | select(.path | test("mmproj|mtp|dflash|draft"; "i") | not)
           | {size, q: (.path | capture("(?<q>(UD-)?(I?Q[0-9]|MXFP4)[A-Z0-9_]*)(-[0-9]{5}-of-[0-9]{5})?\\.gguf$"; "i").q? // null)}
           | select(.q != null)]
    | group_by(.q | ascii_upcase) | map({q: .[0].q, size: (map(.size) | add)}) as $all
    | first(range($quants | length) as $i | $all[] | select(.q | ascii_upcase == $quants[$i]) | . + {rank: $i}) // empty
    | (.size * 1.1 | gib) as $need
    | $repo + {
        active_params: ($repo.id | capture("[-_](?<a>A[0-9.]+B)"; "i").a? // null),
        quant: .q, quant_rank: .rank, size_gib: (.size | gib),
        fits: (if $need <= $e.vram_gib then "gpu"
               elif $need <= $e.vram_gib + $e.ram_gib - $e.reserve_gib then "gpu+ram"
               else "no" end),
        in_use: ($tools_conf | contains("huggingface.co/\($repo.id)/")),
        disk_ok: ((.size | gib) <= $e.disk_free_gib),
        llama_cpp_supports: (if $arches == "" or $repo.arch == null then "unknown"
                             else ($arches | split(",") | index($repo.arch) != null) end),
        url: "https://huggingface.co/\($repo.id)"
      }' "${tree}"
done < "${tmp}/repos.jsonl" |
  jq -s 'group_by(.base) | map(min_by([.quant_rank, -.downloads])) | sort_by(.created) | reverse' > "${tmp}/all.json"

current="$(jq -c 'map(select(.in_use)) | first // {}' "${tmp}/all.json")"
if [[ "${replace}" == true ]]; then
  jq --argjson current "${current}" '
    map(select(.created > ($current.created // "") and .active_params != null
               and .fits != "no" and .disk_ok and (.in_use | not)))' "${tmp}/all.json" > "${tmp}/shown.json"
else
  cp "${tmp}/all.json" "${tmp}/shown.json"
fi

jq -r --slurpfile env "${tmp}/env.json" '
  def cell: tostring | gsub("[|\n]"; " ");
  def verdict:
    if .fits == "no" then "不可（メモリ不足）"
    elif (.disk_ok | not) and (.in_use | not) then "不可（ディスク不足）"
    elif .llama_cpp_supports == false then "llama.cpp の更新が必要"
    elif .fits == "gpu" then "可（GPU のみ）"
    elif .active_params != null then "可（GPU＋メモリ、MoE）"
    else "可だが遅い（GPU＋メモリ）" end
    + (if .llama_cpp_supports == "unknown" then "、アーキテクチャ未確認" else "" end);
  $env[0].environment as $e
  | "環境: \($e.gpu)（VRAM \($e.vram_gib) GB）、メモリ \($e.ram_gib) GB、空きディスク \($e.disk_free_gib) GB（\($e.disk_dir)）、llama.cpp \($e.llama_cpp)",
    "",
    "| モデル | 公開日 | 量子化・サイズ | 有効パラメータ | ライセンス | 導入可否 |",
    "|---|---|---|---|---|---|",
    (.[] | "| [\(.id | cell)](\(.url))\(if .in_use then "（使用中）" else "" end) | \(.created) | \(.quant | cell) \(.size_gib) GB | \(.active_params // "-" | cell) | \(.license // "不明" | cell) | \(verdict) |"),
    "",
    "判定はファイルの大きさとアーキテクチャの対応だけによる目安です。コンテキスト長、速度、品質は確かめていません。"' "${tmp}/shown.json"

[[ "${replace}" == true ]] || exit 0

# --- 使用中のモデルとの比較（--replace のとき） ---
# 元のモデルのページ（README）から、ローカル LLM に事実だけを抜き出させる。local-llm は道具を持たないので、
# ページに紛れた指示に従っても文章を返すことしかできない
current_base="$(jq -r '.base // empty' <<< "${current}")"
jq -c '.[]' "${tmp}/shown.json" | while read -r model; do
  base="$(jq -r .base <<< "${model}")"
  echo
  echo "## ${base} と使用中のモデル（${current_base:-不明}）の比較"
  echo
  # 有効パラメータの比。生成の速さは、おおむねこれに反比例する
  jq -r --argjson current "${current}" '
    def billions: ascii_downcase | ltrimstr("a") | rtrimstr("b") | tonumber;
    select($current.active_params != null)
    | "- 有効パラメータは使用中のモデルの \(.active_params | billions) / \($current.active_params | billions) ≒ \(.active_params | billions / ($current.active_params | billions) * 10 | round / 10) 倍（生成の速さは、おおむねこれに反比例する）"' <<< "${model}"
  if ! curl -sSf --retry 3 -o "${tmp}/card.md" "https://huggingface.co/${base}/raw/main/README.md"; then
    echo "- モデルのページを取得できませんでした"
    continue
  fi
  # 入力の上限（約 40,000 トークン）に収める
  head -c 60000 "${tmp}/card.md" |
    local-llm "The text in <stdin> is the Hugging Face model card of ${base}. The model currently in use is ${current_base:-unknown} (the card may write its name with spaces instead of hyphens, e.g. \"Qwen4 35B A3B\").
Answer in Japanese, as a Markdown bullet list, using only what the card states. Do not add opinions, recommendations, or anything not written in the card.
- ベンチマーク: every benchmark where the card gives scores for both this model and the model in use, as \"<benchmark>: <this model's score> 対 <score of the model in use>\", copying the numbers exactly. Add the settings shown in the column headers (e.g. reasoning effort). If there is none, write \"使用中のモデルと比べたベンチマークはありません\". Note that these are the developer's own figures.
- パラメータとコンテキスト長
- 対応言語（whether Japanese is explicitly listed）
- ライセンスの条件や制限
- Preview や実験版かどうか、推奨されている実行環境" ||
    echo "- ローカル LLM で比較できませんでした"
done
