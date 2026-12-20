#!/usr/bin/env bash
# Debian 13 (trixie) の実 PC をエージェント専用ホストに仕立てる。冪等なので何度実行してもよい。
# 初回起動時（agent-env-firstboot.service）と、管理者が手動で反映するとき（apply.sh）に実行される。
#
# OS パッケージ・ユーザー・更新設定に加え、エージェントのツール（Claude Code、mise）と
# その管理者用の設定まで扱う。agent ユーザーのホームに置くのは秘密情報と作業中のリポジトリだけで、ここでは扱わない。
set -euo pipefail

ENV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENT_USER=agent

# 見出しに、bootstrap を始めてからの経過秒数を付ける（どの節に時間がかかっているかを見るため）
log() { printf '\n==> %s [%d 秒]\n' "$*" "${SECONDS}"; }
# 作るファイルの権限を、呼び出し元の umask に左右されないようにする
umask 022
[[ $EUID -eq 0 ]] || { echo "root で実行してください" >&2; exit 1; }

# 配布物（tar.gz）を SHA256 で検証し、中の実行ファイルを /usr/local/bin に置く。前回と同じ配布物なら何もしない。
# 置き換えたら、1 つ目の引数の名前の変数を true にする（呼び出し側が、サービスを再起動するかの判断に使う）
install_release_bin() { # <変数名> <置く名前> <URL> <SHA256> <tar 内のパス>
  local changed="$1" name="$2" url="$3" sha256="$4" member="$5" stamp="/usr/local/lib/agent-env/${2}.sha256" tmp
  if [[ -x "/usr/local/bin/${name}" && "$(cat "${stamp}" 2>/dev/null || true)" == "${sha256}" ]]; then
    return 0
  fi
  tmp="$(mktemp -d)"
  curl -fsSL -o "${tmp}/a.tar.gz" "${url}"
  echo "${sha256}  ${tmp}/a.tar.gz" | sha256sum -c --quiet -
  tar -xzf "${tmp}/a.tar.gz" -C "${tmp}" --no-same-owner "${member}"
  install -m 0755 "${tmp}/${member}" "/usr/local/bin/${name}"
  install -d -m 0755 /usr/local/lib/agent-env
  echo "${sha256}" > "${stamp}"
  rm -rf "${tmp}"
  printf -v "${changed}" true
}

log "apt リポジトリ（Debian 以外）"
export DEBIAN_FRONTEND=noninteractive
# HTTPS のリポジトリを読むには ca-certificates が先に要る
apt-get update -q
apt-get install -y -q --no-install-recommends ca-certificates
# 署名鍵はリポジトリに同梱する（取得時に fingerprint を確認済み。各 .sources のコメントを参照）
install -d -m 0755 /etc/apt/keyrings
install -m 0644 "${ENV_DIR}"/system/apt/keyrings/*.asc /etc/apt/keyrings/
install -m 0644 "${ENV_DIR}"/system/apt/sources/*.sources /etc/apt/sources.list.d/

log "apt パッケージ"
apt-get update -q
# コメント・空行を除いて packages.txt を読む
mapfile -t PKGS < <(sed -e 's/#.*//' -e '/^\s*$/d' "${ENV_DIR}/packages.txt")
apt-get install -y -q --no-install-recommends "${PKGS[@]}"

log "エージェント用ユーザー: ${AGENT_USER}"
if ! id "${AGENT_USER}" >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash "${AGENT_USER}"
fi
# sudo は付与しない。root が必要なもの（apt パッケージやツールの導入）はこのリポジトリに書く。
# owner は agent にパスワード無しで切り替えられる（ssh -t agent-box sudo -iu agent）。書式を確かめてから置く
visudo -cqf "${ENV_DIR}/system/sudo/agent-env-owner"
install -m 0440 "${ENV_DIR}/system/sudo/agent-env-owner" /etc/sudoers.d/agent-env-owner

# shellcheck disable=SC1091 # 変数を定義するだけのファイル
source "${ENV_DIR}/tools.conf"

log "ttyd"
if [[ "$(sha256sum /usr/local/bin/ttyd 2>/dev/null | cut -d' ' -f1)" != "${TTYD_SHA256}" ]]; then
  tmp="$(mktemp -d)"
  curl -fsSL -o "${tmp}/ttyd" "https://github.com/tsl0922/ttyd/releases/download/${TTYD_VERSION}/ttyd.x86_64"
  echo "${TTYD_SHA256}  ${tmp}/ttyd" | sha256sum -c --quiet
  install -m 0755 "${tmp}/ttyd" /usr/local/bin/ttyd
  rm -rf "${tmp}"
fi

log "ブラウザの端末の画面"
# system/terminal/index.html の「@@include <名前>@@」の行を、xterm.js の npm のパッケージのファイルに置き換えて置く。
# ttyd はページをリクエストのたびに読むので、置き換えれば次に開いたときから使われる
tmp="$(mktemp -d)"
# fetch_npm <パッケージ名> <版> <integrity> <取り出すファイル>...（package/<ディレクトリ>/<名前> を ${tmp}/<名前> に取り出す）
fetch_npm() {
  local name="$1" version="$2" integrity="$3"
  shift 3
  curl -fsSL -o "${tmp}/pkg.tgz" "https://registry.npmjs.org/${name}/-/${name#*/}-${version}.tgz"
  if [[ "sha512-$(openssl dgst -sha512 -binary "${tmp}/pkg.tgz" | base64 -w0)" != "${integrity}" ]]; then
    echo "${name} ${version} の integrity が tools.conf と一致しません" >&2
    return 1
  fi
  tar -xzf "${tmp}/pkg.tgz" -C "${tmp}" --strip-components=2 "$@"
}
fetch_npm @xterm/xterm "${XTERM_VERSION}" "${XTERM_INTEGRITY}" package/lib/xterm.js package/css/xterm.css
fetch_npm @xterm/addon-fit "${XTERM_ADDON_FIT_VERSION}" "${XTERM_ADDON_FIT_INTEGRITY}" package/lib/addon-fit.js
fetch_npm @xterm/addon-unicode11 "${XTERM_ADDON_UNICODE11_VERSION}" "${XTERM_ADDON_UNICODE11_INTEGRITY}" package/lib/addon-unicode11.js
awk -v dir="${tmp}" '
  /^@@include [^ ]+@@$/ {
    file = dir "/" substr($2, 1, length($2) - 2)
    if ((getline line < file) <= 0) { print "読めません: " file > "/dev/stderr"; exit 1 }
    do print line; while ((getline line < file) > 0)
    close(file)
    next
  }
  { print }' "${ENV_DIR}/system/terminal/index.html" > "${tmp}/terminal.html"
install -d -m 0755 /usr/local/share/agent-env
install -m 0644 "${tmp}/terminal.html" /usr/local/share/agent-env/terminal.html
rm -rf "${tmp}"

log "エージェントのツールの管理者用設定"
# ユーザー・プロジェクトの設定より優先される。root 所有なので agent ユーザーは変更できない
install -d -m 0755 /etc/claude-code
install -m 0644 "${ENV_DIR}/system/claude-code/managed-settings.json" /etc/claude-code/
# エージェントへの指示。Claude Code は管理者用の CLAUDE.md として読む（ユーザーは除外できない）。毎回のリクエストに含まれるので短くし、
# ローカル LLM の呼び出し方の詳細は、必要なときにエージェントが読む別のファイルにする
install -m 0644 "${ENV_DIR}/system/agents/instructions.md" /etc/claude-code/CLAUDE.md
install -d -m 0755 /etc/agent-env
install -m 0644 "${ENV_DIR}/system/agents/local-llm.md" /etc/agent-env/local-llm.md
# ローカル LLM に一度だけ依頼し、応答だけを表示するコマンド
install -m 0755 "${ENV_DIR}/system/agents/local-llm.sh" /usr/local/bin/local-llm
install -m 0644 "${ENV_DIR}/system/profile.d/agent-env-mise.sh" /etc/profile.d/
install -d -m 0755 /etc/mise
install -m 0644 "${ENV_DIR}/system/mise/config.toml" /etc/mise/config.toml
# グローバルの言語ツール（Java、Go、Node.js、pnpm）を agent ユーザーとして入れる。
# 失敗しても残りの設定は続ける（次の bootstrap で再試行する）
if ! runuser -u "${AGENT_USER}" -- env -C "/home/${AGENT_USER}" HOME="/home/${AGENT_USER}" MISE_YES=1 mise install; then
  echo "警告: mise のツールのインストールに失敗しました。次の bootstrap（apply.sh）で再試行します" >&2
fi

log "agent ユーザーの dotfiles（.tmux.conf と .bashrc）"
# 公開リポジトリを ~/dotfiles に置き、bootstrap のたびに最新にする。
# .gitconfig などほかのファイルは、この PC の設定（GitHub のトークンの使い分けなど）と合わないので使わない。
# 失敗しても残りの設定は続ける（次の bootstrap で再試行する）
DOTFILES_REPO=https://github.com/Siroshun09/dotfiles.git
# shellcheck disable=SC2016 # agent ユーザーの bash で展開する
if ! runuser -u "${AGENT_USER}" -- env -C "/home/${AGENT_USER}" HOME="/home/${AGENT_USER}" bash -euo pipefail -c '
  if [[ -d dotfiles/.git ]]; then
    git -C dotfiles pull -q --ff-only
  else
    git clone -q "$1" dotfiles
  fi
  for f in .tmux.conf .bashrc; do
    [[ -f "dotfiles/${f}" ]] || continue
    # 既存のファイル（Debian の既定の .bashrc など）は一度だけ退避する
    if [[ -e "${f}" && ! -L "${f}" && ! -e "${f}.orig" ]]; then
      mv "${f}" "${f}.orig"
    fi
    ln -sfn "dotfiles/${f}" "${f}"
  done
' _ "${DOTFILES_REPO}"; then
  echo "警告: dotfiles の反映に失敗しました。次の bootstrap（apply.sh）で再試行します" >&2
fi

log "GitHub のトークンの使い分け（持ち主ごとの fine-grained PAT）"
# git はリモートの URL の持ち主、gh は操作対象のリポジトリの持ち主で、トークンを選ぶ。
# トークン自体は agent ユーザーが agent-env-github-token set <owner> で保存する（リポジトリにも ISO にも入らない）
install -m 0755 "${ENV_DIR}/system/github/agent-env-github-token.sh" /usr/local/bin/agent-env-github-token
install -m 0755 "${ENV_DIR}/system/github/git-credential-agent-env.sh" /usr/local/bin/git-credential-agent-env
install -m 0755 "${ENV_DIR}/system/github/gh.sh" /usr/local/bin/gh
git config --system --replace-all credential.https://github.com.helper agent-env
git config --system credential.https://github.com.useHttpPath true
# SSH の URL は HTTPS に読み替える（SSH の鍵は置かないので、トークンを使える HTTPS に統一する）
git config --system --unset-all url.https://github.com/.insteadOf || true
git config --system --add url.https://github.com/.insteadOf git@github.com:
git config --system --add url.https://github.com/.insteadOf ssh://git@github.com/
# デフォルトブランチへの force push と削除を止める pre-push フックを、すべてのリポジトリに適用する。
# ほかのフックは、リポジトリ自身のフック（.git/hooks）を実行する。push-to-checkout と proc-receive は、
# フックがあるだけで git の動作が変わるので置かない
hooks=/etc/agent-env/git-hooks
rm -rf "${hooks}"
install -d -m 0755 "${hooks}"
install -m 0755 "${ENV_DIR}/system/github/git-hooks/pre-push" "${ENV_DIR}/system/github/git-hooks/run-repo-hook" "${hooks}/"
for h in applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit prepare-commit-msg commit-msg \
  post-commit pre-rebase post-checkout post-merge post-rewrite reference-transaction pre-auto-gc post-index-change \
  sendemail-validate pre-receive update post-receive post-update; do
  ln -s run-repo-hook "${hooks}/${h}"
done
git config --system core.hooksPath "${hooks}"

log "NVIDIA ドライバー（NVIDIA の GPU がある場合だけ）"
# DKMS でビルドするオープン版のカーネルモジュールと、計算用（CUDA）のライブラリだけを入れる（画面表示用は入れない）。
# ドライバーのブランチは nvidia-driver-pinning-* で固定し、上げるときはここを書き換える
NVIDIA_PKGS=(linux-headers-amd64 nvidia-driver-pinning-620 nvidia-kernel-open-dkms nvidia-driver-cuda)
has_nvidia_gpu() {
  local d
  for d in /sys/bus/pci/devices/*; do
    [[ "$(cat "$d/vendor")" == 0x10de && "$(cat "$d/class")" == 0x03* ]] && return 0
  done
  return 1
}
if has_nvidia_gpu; then
  # Secure Boot が有効なら、モジュールの署名鍵の MOK 登録を申請する（インストール中に申請済みなら何もしない）
  # 失敗しても残りの設定は続ける（ドライバーは入り、署名鍵の登録が済めば読み込まれる）
  if ! "${ENV_DIR}/mok-enroll.sh"; then
    echo "警告: MOK の登録申請に失敗しました。次の bootstrap（apply.sh）で再試行します" >&2
  fi
  apt-get install -y -q --no-install-recommends "${NVIDIA_PKGS[@]}"
  if ! nvidia-smi >/dev/null 2>&1; then
    # 初回は nouveau の無効化（initramfs）と、MOK の承認のために再起動が要る
    echo "NVIDIA ドライバーを使うには再起動が必要です（sudo reboot）"
    echo "agent-env: NVIDIA ドライバー" >> /run/reboot-required.pkgs
    touch /run/reboot-required
  fi
else
  echo "NVIDIA の GPU が無いのでスキップします"
fi

log "ローカル LLM（llama.cpp）"
# 本体は GPU が無くても入れる（CPU でも動き、CI で検査できるため）。モデルとサーバーは NVIDIA の GPU がある場合だけ
llama_dir="/opt/llama.cpp/${LLAMA_CPP_VERSION}"
if [[ ! -x "${llama_dir}/llama-server" ]]; then
  tmp="$(mktemp -d)"
  tarball="${tmp}/llama.tar.gz"
  curl -fsSL -o "${tarball}" \
    "https://github.com/ggml-org/llama.cpp/releases/download/${LLAMA_CPP_VERSION}/llama-${LLAMA_CPP_VERSION}-bin-ubuntu-cuda-13.5-x64.tar.gz"
  echo "${LLAMA_CPP_SHA256}  ${tarball}" | sha256sum -c --quiet -
  mkdir -p "${tmp}/x"
  tar -xzf "${tarball}" -C "${tmp}/x" --strip-components=1 --no-same-owner
  # 配布物のディレクトリは誰でも書き込める権限（777）なので、root 以外が書き換えられないようにする
  chmod -R go-w "${tmp}/x"
  chmod 0755 "${tmp}/x"
  install -d -m 0755 /opt/llama.cpp
  rm -rf "${llama_dir}"
  mv "${tmp}/x" "${llama_dir}"
  rm -rf "${tmp}"
fi
ln -sfn "${LLAMA_CPP_VERSION}" /opt/llama.cpp/current
# 古いバージョンを消す（動作中のサーバーは、再起動するまで古いファイルを使い続ける）
find /opt/llama.cpp -mindepth 1 -maxdepth 1 -type d ! -name "${LLAMA_CPP_VERSION}" -exec rm -rf {} +

# サーバーを動かすユーザー。GPU が無くても作る（LAN への通信を止めるファイアウォールが名前で指定するため）
if ! id llama >/dev/null 2>&1; then
  useradd --system --no-create-home --home-dir /var/lib/llama --shell /usr/sbin/nologin llama
fi
# チャットで Web のページを読むツール（MCP サーバー）。GPU が無くても入れる（CI で検査できるため）。
# llama-server がツールの呼び出しごとに起動するので、置き換えても再起動は要らない（webfetch_changed は使わない）
# shellcheck disable=SC2034
webfetch_changed=false
install_release_bin webfetch_changed agent-env-webfetch \
  "https://github.com/Siroshun09/agent-env/releases/download/envs/debian-pc/webfetch/${WEBFETCH_VERSION}/agent-env-webfetch-linux-amd64.tar.gz" \
  "${WEBFETCH_SHA256}" agent-env-webfetch

if has_nvidia_gpu; then
  # 配布バイナリが使う CUDA ランタイム（ドライバーと同じ NVIDIA のリポジトリから）
  apt-get install -y -q --no-install-recommends cuda-cudart-13-5 libcublas-13-5
  # モデルの置き場所は root 所有にする（llama ユーザーは読むだけ。llama-server が乗っ取られても、
  # root が書き込む場所にシンボリックリンクを置けないように）
  install -d -m 0755 -o root -g root /var/lib/llama /var/lib/llama/models
  keep=()
  for entry in "${LLAMA_FILES[@]}"; do
    read -r name url sha256 <<< "${entry}"
    file="/var/lib/llama/models/${name}"
    if [[ ! -f "${file}" ]]; then
      # 数十 GB あるので、失敗して再試行したときは途中から再開する。止まった接続は 2 分で切る
      curl -fL --retry 5 --speed-limit 1024 --speed-time 120 -C - -o "${file}.part" "${url}" || {
        rc=$?
        # HTTP のエラー（途中のファイルが本来より大きいときの 416 など）は、途中のファイルを消してやり直す
        if [[ ${rc} -eq 22 ]]; then rm -f "${file}.part"; fi
        echo "モデル（${name}）のダウンロードに失敗しました（curl: ${rc}）" >&2
        exit 1
      }
      if ! echo "${sha256}  ${file}.part" | sha256sum -c --quiet -; then
        # 壊れた途中のファイルから再開し続けないように消す
        rm -f "${file}.part"
        echo "モデル（${name}）の SHA256 が一致しません" >&2
        exit 1
      fi
      chmod 0644 "${file}.part"
      mv "${file}.part" "${file}"
    fi
    keep+=(! -path "${file}")
  done
  # 使わなくなったモデルと、途中のファイルを消す
  find /var/lib/llama/models -maxdepth 1 \( -name '*.gguf' -o -name '*.gguf.part' \) "${keep[@]}" -delete

  # モデルの一覧（llama-server のルーターモードが読む）と、チャットで使えるツール（MCP サーバー）の一覧
  preset_changed=false
  for f in llama-models.ini llama-mcp.json; do
    if ! cmp -s "${ENV_DIR}/system/${f}" "/etc/agent-env/${f}"; then
      install -D -m 0644 "${ENV_DIR}/system/${f}" "/etc/agent-env/${f}"
      preset_changed=true
    fi
  done
  install -m 0644 "${ENV_DIR}/system/agent-env-llama.service" /etc/systemd/system/
  systemctl enable agent-env-llama.service
  if [[ -d /run/systemd/system ]]; then
    systemctl daemon-reload
    # 作業中のセッションを持たないので、モデルや llama.cpp が変わったら再起動してよい
    # ドライバーを入れた直後（再起動前）は GPU を使えないので起動しない（起動時に自動で起動する）
    if ! nvidia-smi >/dev/null 2>&1; then
      echo "GPU を使えないので、llama-server は再起動後に起動します"
    elif [[ "${preset_changed}" == true || "$(readlink /proc/"$(systemctl show -p MainPID --value agent-env-llama)"/exe 2>/dev/null || true)" != "${llama_dir}/llama-server" ]]; then
      systemctl restart --no-block agent-env-llama.service
    fi
  fi
else
  echo "NVIDIA の GPU が無いので、モデルとサーバーは入れません"
fi

log "agent と llama から LAN・tailnet への通信を止めるファイアウォール"
# インターネットとこの PC の中への通信は止めない（system/network/egress.nft）。
# ユーザーの名前で指定するので、agent と llama のユーザーを作った後に読み込む
install -D -m 0644 "${ENV_DIR}/system/network/egress.nft" /etc/agent-env/egress.nft
install -m 0644 "${ENV_DIR}/system/network/agent-env-egress.service" /etc/systemd/system/
systemctl enable agent-env-egress.service
if [[ -d /run/systemd/system ]]; then
  systemctl daemon-reload
  # 動作中なら、テーブルを 1 回で入れ替える（止めている時間がない）
  systemctl reload-or-restart agent-env-egress.service
fi

log "監視（VictoriaMetrics、VictoriaLogs、node_exporter）とアラート（vmalert、Alertmanager）"
monitoring_changed=false
install_release_bin monitoring_changed node_exporter \
  "https://github.com/prometheus/node_exporter/releases/download/${NODE_EXPORTER_VERSION}/node_exporter-${NODE_EXPORTER_VERSION#v}.linux-amd64.tar.gz" \
  "${NODE_EXPORTER_SHA256}" "node_exporter-${NODE_EXPORTER_VERSION#v}.linux-amd64/node_exporter"
install_release_bin monitoring_changed victoria-metrics \
  "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/${VICTORIA_METRICS_VERSION}/victoria-metrics-linux-amd64-${VICTORIA_METRICS_VERSION}.tar.gz" \
  "${VICTORIA_METRICS_SHA256}" victoria-metrics-prod
install_release_bin monitoring_changed victoria-logs \
  "https://github.com/VictoriaMetrics/VictoriaLogs/releases/download/${VICTORIA_LOGS_VERSION}/victoria-logs-linux-amd64-${VICTORIA_LOGS_VERSION}.tar.gz" \
  "${VICTORIA_LOGS_SHA256}" victoria-logs-prod
install_release_bin monitoring_changed vmalert \
  "https://github.com/VictoriaMetrics/VictoriaMetrics/releases/download/${VMUTILS_VERSION}/vmutils-linux-amd64-${VMUTILS_VERSION}.tar.gz" \
  "${VMUTILS_SHA256}" vmalert-prod
install_release_bin monitoring_changed alertmanager \
  "https://github.com/prometheus/alertmanager/releases/download/${ALERTMANAGER_VERSION}/alertmanager-${ALERTMANAGER_VERSION#v}.linux-amd64.tar.gz" \
  "${ALERTMANAGER_SHA256}" "alertmanager-${ALERTMANAGER_VERSION#v}.linux-amd64/alertmanager"
# 削除などの管理用 API の鍵（初回だけ生成する。確認: sudo cat /etc/agent-env/monitoring-admin.key）
install -d -m 0755 /etc/agent-env /etc/agent-env/monitoring
if [[ ! -s /etc/agent-env/monitoring-admin.key ]]; then
  (umask 077 && openssl rand -hex 32 > /etc/agent-env/monitoring-admin.key)
fi
# 設定とユニット（変わったら、サービスを再起動する）
install_if_changed() { # <ファイル> <置く場所> <権限>
  if ! cmp -s "$1" "$2"; then
    install -m "$3" "$1" "$2"
    monitoring_changed=true
  fi
}
for f in scrape.yml alerts-metrics.yml alerts-logs.yml alertmanager.yml; do
  install_if_changed "${ENV_DIR}/system/monitoring/${f}" "/etc/agent-env/monitoring/${f}" 0644
done
# アラートの通知先（Discord の Webhook の URL）。秘密情報なのでリポジトリには入れず、管理者が置く（README の「監視」）。
# 無いか空なら Alertmanager は起動しない（ユニットの ConditionFileNotEmpty）
if [[ -s /etc/agent-env/alert-discord-webhook ]]; then
  chown root:root /etc/agent-env/alert-discord-webhook
  chmod 0600 /etc/agent-env/alert-discord-webhook
else
  echo "警告: アラートの通知先がありません。README の「監視」を見て /etc/agent-env/alert-discord-webhook を置いてください"
fi
# node_exporter が読むファイル（GPU の指標）の置き場所。書くのは root（agent-env-gpu-metrics）だけ
install -d -m 0755 /var/lib/agent-env /var/lib/agent-env/node-exporter
MONITORING_UNITS=(agent-env-victoriametrics.service agent-env-victorialogs.service agent-env-node-exporter.service
  agent-env-victoriametrics-system.service agent-env-victorialogs-system.service agent-env-vmalert-metrics.service
  agent-env-vmalert-logs.service agent-env-alertmanager.service)
for u in "${MONITORING_UNITS[@]}"; do
  install_if_changed "${ENV_DIR}/system/monitoring/${u}" "/etc/systemd/system/${u}" 0644
done
systemctl enable "${MONITORING_UNITS[@]}"
if has_nvidia_gpu; then
  install -d -m 0755 /usr/local/libexec/agent-env
  install -m 0755 "${ENV_DIR}/system/monitoring/gpu-metrics.sh" /usr/local/libexec/agent-env/gpu-metrics.sh
  install -m 0644 "${ENV_DIR}/system/monitoring/agent-env-gpu-metrics.service" "${ENV_DIR}/system/monitoring/agent-env-gpu-metrics.timer" /etc/systemd/system/
  systemctl enable agent-env-gpu-metrics.timer
else
  echo "NVIDIA の GPU が無いので、GPU の指標は取りません"
fi
# 再起動待ち（agent-env-security-metrics が書くファイル。アラートの条件は alerts-metrics.yml）
install -d -m 0755 /usr/local/libexec/agent-env
install -m 0755 "${ENV_DIR}/system/monitoring/security-metrics.sh" /usr/local/libexec/agent-env/security-metrics.sh
install -m 0644 "${ENV_DIR}/system/monitoring/agent-env-security-metrics.service" "${ENV_DIR}/system/monitoring/agent-env-security-metrics.timer" /etc/systemd/system/
systemctl enable agent-env-security-metrics.timer
# システムのログ（journald）を agent-env-victorialogs-system に送る
install -d -m 0755 /etc/systemd/journal-upload.conf.d /etc/systemd/system/systemd-journal-upload.service.d
install_if_changed "${ENV_DIR}/system/monitoring/journal-upload.conf" /etc/systemd/journal-upload.conf.d/agent-env.conf 0644
install_if_changed "${ENV_DIR}/system/monitoring/systemd-journal-upload.override.conf" \
  /etc/systemd/system/systemd-journal-upload.service.d/agent-env.conf 0644
systemctl enable systemd-journal-upload.service
# 居座りに使われる場所の書き換えを auditd で記録し、journald にも送る（system/audit/）。
# agent の systemd のユーザーユニットの置き場所は、監視のために先に作っておく（無いと規則を読み込めない）
runuser -u "${AGENT_USER}" -- mkdir -p "/home/${AGENT_USER}/.config/systemd/user"
install -m 0640 "${ENV_DIR}/system/audit/agent-env.rules" /etc/audit/rules.d/agent-env.rules
install -m 0640 "${ENV_DIR}/system/audit/agent-env-syslog.conf" /etc/audit/plugins.d/agent-env-syslog.conf
if [[ -d /run/systemd/system ]]; then
  systemctl daemon-reload
  # 監視は作業中のセッションを持たないので、変わったら再起動してよい
  if [[ "${monitoring_changed}" == true ]]; then
    systemctl restart --no-block "${MONITORING_UNITS[@]}" systemd-journal-upload.service
  else
    systemctl start --no-block "${MONITORING_UNITS[@]}" systemd-journal-upload.service
  fi
  if has_nvidia_gpu; then systemctl start --no-block agent-env-gpu-metrics.timer; fi
  systemctl start --no-block agent-env-security-metrics.timer
  # 監視の規則は毎回読み込む（前回の読み込みに失敗していても、ファイルが同じだからと飛ばさない）。
  # 出力（読み込みの状態や、-w の規則ごとの「Old style watch rules are slower」）は多いので、失敗したときだけ表示する。
  # 読み込めたかは、規則が実際に入っていることで確かめる
  if ! out="$(augenrules --load 2>&1)" || ! auditctl -l | grep -q 'agent-env-'; then
    echo "${out}" >&2
    echo "auditd の規則を読み込めませんでした（確認: sudo auditctl -l）" >&2
    exit 1
  fi
  # 設定（plugins.d）を読み直させる（Debian の auditd.service は systemctl reload に対応していない）
  auditctl --signal reload
fi

log "Mac のブラウザから接続するためのサービス"
# エージェントの作業場所。ブラウザの端末のセッションはここで始まる。
# agent ユーザーとして作る（root で agent のホーム以下を操作すると、agent が置いたシンボリックリンクを
# たどって別の場所の所有者や権限を変えてしまうため）
runuser -u "${AGENT_USER}" -- mkdir -p "/home/${AGENT_USER}/work"
install -d -m 0755 /etc/agent-env
# ブラウザの端末のパスワード（初回だけ生成する。確認: sudo cat /etc/agent-env/terminal.env）
if [[ ! -s /etc/agent-env/terminal.env ]]; then
  (umask 077 && printf 'TERMINAL_PASSWORD=%s\n' "$(openssl rand -hex 16)" > /etc/agent-env/terminal.env)
fi
# 外出先のブラウザから開けるように、画面を tailnet に公開するコマンド（管理者が手動で実行する）
install -m 0755 "${ENV_DIR}/system/agent-env-tailnet-serve.sh" /usr/local/sbin/agent-env-tailnet-serve
UNITS=(agent-env-terminal.service agent-env-tmux-viewer.service agent-env-gateway.service)
for u in "${UNITS[@]}"; do
  install -m 0644 "${ENV_DIR}/system/${u}" /etc/systemd/system/
done
systemctl enable "${UNITS[@]}"

# ゲートウェイ（gateway/）は、このリポジトリのリリース（release ワークフロー）でビルドしたものを使う
gateway_changed=false
install_release_bin gateway_changed agent-env-gateway \
  "https://github.com/Siroshun09/agent-env/releases/download/envs/debian-pc/gateway/${GATEWAY_VERSION}/agent-env-gateway-linux-amd64.tar.gz" \
  "${GATEWAY_SHA256}" agent-env-gateway
# ブラウザの端末の内容を読むだけのページ（tools/tmux-viewer）も、このリポジトリのリリースを使う
viewer_changed=false
install_release_bin viewer_changed agent-env-tmux-viewer \
  "https://github.com/Siroshun09/agent-env/releases/download/tools/tmux-viewer/${TMUX_VIEWER_VERSION}/agent-env-tmux-viewer-linux-amd64.tar.gz" \
  "${TMUX_VIEWER_SHA256}" agent-env-tmux-viewer

# systemd が動いている（コンテナでの検査ではない）なら、止まっていれば起動する。
# 端末は動作中なら再起動しない（作業中のセッションを切らないため）。ユニットの変更は次の再起動で反映される。
# ゲートウェイと閲覧のページは変わったら再起動する（ブラウザの端末は自動で接続し直し、tmux のセッションはそのまま残る）
if [[ -d /run/systemd/system ]]; then
  systemctl daemon-reload
  systemctl start --no-block agent-env-terminal.service
  if [[ "${viewer_changed}" == true ]]; then
    systemctl restart --no-block agent-env-tmux-viewer.service
  else
    systemctl start --no-block agent-env-tmux-viewer.service
  fi
  if [[ "${gateway_changed}" == true ]]; then
    systemctl restart --no-block agent-env-gateway.service
  else
    systemctl start --no-block agent-env-gateway.service
  fi
fi

log "定期実行（automations.conf。リポジトリの automations/<名前>/run を agent ユーザーで実行する）"
# shellcheck disable=SC1091 # 変数を定義するだけのファイル
source "${ENV_DIR}/automations.conf"
repo_dir="$(cd "${ENV_DIR}/../.." && pwd)"
sed "s|@REPO_DIR@|${repo_dir}|" "${ENV_DIR}/system/automation/agent-env-automation@.service" \
  > /etc/systemd/system/agent-env-automation@.service
install -d -m 0700 /etc/agent-env/automations
automation_timers=()
for entry in "${AUTOMATIONS[@]}"; do
  read -r name calendar <<< "${entry}"
  [[ "${name}" =~ ^[a-z0-9-]+$ && -x "${repo_dir}/automations/${name}/run" ]] || {
    echo "定期実行する処理がありません: automations/${name}/run" >&2
    exit 1
  }
  systemd-analyze calendar "${calendar}" > /dev/null
  timer="agent-env-automation-${name}.timer"
  printf '[Unit]\nDescription=Automation %s (agent)\n\n[Timer]\nOnCalendar=%s\nPersistent=true\nRandomizedDelaySec=5min\nUnit=agent-env-automation@%s.service\n\n[Install]\nWantedBy=timers.target\n' \
    "${name}" "${calendar}" "${name}" > "/etc/systemd/system/${timer}"
  systemctl enable --quiet "${timer}"
  automation_timers+=("${timer}")
done
# 一覧から消したものは、止めて消す
for f in /etc/systemd/system/agent-env-automation-*.timer; do
  [[ -e "${f}" && " ${automation_timers[*]} " != *" ${f##*/} "* ]] || continue
  if [[ -d /run/systemd/system ]]; then systemctl stop "${f##*/}"; fi
  systemctl disable --quiet "${f##*/}"
  rm "${f}"
done
if [[ -d /run/systemd/system ]]; then
  systemctl daemon-reload
  if [[ ${#automation_timers[@]} -gt 0 ]]; then systemctl start --no-block "${automation_timers[@]}"; fi
fi

log "Tailscale（外出先からの接続。ログインと接続は管理者が手動で行う）"
# 診断ログの送信を止める。設定が変わったら tailscaled を再起動する（接続・切断の状態は保たれる）
dropin=/etc/systemd/system/tailscaled.service.d/agent-env.conf
if ! cmp -s "${ENV_DIR}/system/tailscale/tailscaled-agent-env.conf" "${dropin}"; then
  install -D -m 0644 "${ENV_DIR}/system/tailscale/tailscaled-agent-env.conf" "${dropin}"
  if [[ -d /run/systemd/system ]]; then
    systemctl daemon-reload
    systemctl try-restart tailscaled.service
  fi
fi

log "Debian の自動セキュリティ更新"
# OS のパッチは unattended-upgrades で自動適用する。このリポジトリの変更は自動では反映しない（apply.sh で手動）
install -m 0644 "${ENV_DIR}/system/apt/52agent-env-unattended-upgrades" /etc/apt/apt.conf.d/

log "SSH ホスト鍵の fingerprint をコンソールのログイン画面に表示"
# 再インストールでホスト鍵が変わるので、初回接続時にこの表示と照合する
mkdir -p /etc/issue.d
for k in /etc/ssh/ssh_host_*_key.pub; do
  if [[ -f "$k" ]]; then ssh-keygen -lf "$k"; fi
done | sed 's/^/SSH host key: /' > /etc/issue.d/agent-env-ssh.issue

log "完了"
