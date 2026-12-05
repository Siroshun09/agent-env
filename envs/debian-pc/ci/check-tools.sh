#!/usr/bin/env bash
# bootstrap の冪等性と、エージェントのツール・管理者用の設定・ローカル LLM・監視のツールの配置を確認する。
# Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
# su - agent -c の中身は agent のシェルで展開するので、単一引用符で渡す
# shellcheck disable=SC2016
set -euo pipefail

# agent が ~/work を root 所有のディレクトリへのシンボリックリンクにしても、2 回目の bootstrap がそれを変えないこと
su - agent -c 'rm -r ~/work && ln -s /var/lib ~/work'
/src/envs/debian-pc/bootstrap.sh | tee /tmp/bootstrap.log
test "$(stat -c '%U %a' /var/lib)" = "root 755"
su - agent -c 'rm ~/work && mkdir ~/work'
id agent
grep "^agent:" /etc/subuid /etc/subgid
test -f /etc/apt/apt.conf.d/52agent-env-unattended-upgrades

# エージェントのツール
claude --version && mise --version && gh --version && tailscale version
grep -qx 'Environment=TS_NO_LOGS_NO_SUPPORT=true' /etc/systemd/system/tailscaled.service.d/agent-env.conf
test -f /etc/claude-code/managed-settings.json
# agent ユーザーの dotfiles。tmux が設定をエラー無く読め、.tmux.conf の端末の種類（tmux-256color）が使えること
su - agent -c 'test "$(readlink ~/.tmux.conf)" = dotfiles/.tmux.conf && test "$(readlink ~/.bashrc)" = dotfiles/.bashrc'
su - agent -c 'tmux -L ci -f /dev/null new-session -d && tmux -L ci source-file ~/.tmux.conf && tmux -L ci kill-server'
infocmp tmux-256color >/dev/null
# owner はパスワード無しで agent になれるが、root にはなれない（CI のコンテナには owner がいないので作る）
id owner >/dev/null 2>&1 || useradd owner
runuser -u owner -- sudo -n -iu agent whoami | grep -qx agent
if runuser -u owner -- sudo -n true 2>/dev/null; then exit 1; fi
if runuser -u agent -- sudo -n -u owner true 2>/dev/null; then exit 1; fi
# mise のグローバルの言語ツールと Codex CLI
su - agent -c 'java -version && go version && node --version && pnpm --version && codex --version'
# Codex のサンドボックス用の bubblewrap と、ローカル LLM に依頼するコマンド（サーバーが無ければすぐ失敗する）
command -v bwrap
su - agent -c 'if local-llm hello < /dev/null 2> /tmp/local-llm.err; then exit 1; fi; grep -q "接続できません" /tmp/local-llm.err'

# bootstrap はもう一度実行しても成功する。定期実行の一覧に無いタイマーは消す（最後に確かめる）
cp /etc/systemd/system/agent-env-automation-anthropic-blog.timer /etc/systemd/system/agent-env-automation-removed.timer
systemctl enable --quiet agent-env-automation-removed.timer
/src/envs/debian-pc/bootstrap.sh > /tmp/bootstrap-3.log 2>&1 || { cat /tmp/bootstrap-3.log; exit 1; }
# エージェントへの指示。詳細のファイルを指していること
cmp /src/envs/debian-pc/system/agents/instructions.md /etc/claude-code/CLAUDE.md
cmp /src/envs/debian-pc/system/agents/local-llm.md /etc/agent-env/local-llm.md
grep -q "/etc/agent-env/local-llm.md" /etc/claude-code/CLAUDE.md
# Codex は管理者用の設定の developer_instructions で読む（TOML として読めること）
python3 -c 'import sys, tomllib; c = tomllib.load(open("/etc/codex/managed_config.toml", "rb")); sys.exit(c["developer_instructions"] != open("/etc/claude-code/CLAUDE.md").read())'
# Codex のサンドボックスで書き込みを許可するディレクトリが、agent ユーザーの所有で存在すること
python3 -c 'import tomllib; print("\n".join(tomllib.load(open("/etc/codex/managed_config.toml", "rb"))["permissions"]["agent-env"]["filesystem"]))' \
  | while read -r d; do test "$(stat -c %U "${d}")" = agent; done
# Codex が権限プロファイルを読み、外向きの通信と ~/.gradle への書き込みが有効になっていること（ログイン不要の確認用コマンド）
su - agent -c 'cd ~/work && codex debug prompt-input' > /tmp/codex-prompt.json
grep -q 'Network access is enabled' /tmp/codex-prompt.json || { cat /tmp/codex-prompt.json; exit 1; }
grep -q 'access=\\"write\\"><path>/home/agent/.gradle</path>' /tmp/codex-prompt.json
# 管理者用の設定は agent ユーザーの設定（ユーザー単位・プロジェクト単位）より優先される
su - agent -c "claude update" 2>&1 | grep -q "disabled by your administrator"

# NVIDIA ドライバー: GPU が無い CI では入れないが、リポジトリと依存関係が解決できることを確認する
grep -q "NVIDIA の GPU が無いのでスキップします" /tmp/bootstrap.log
pkgs="$(sed -n 's/^NVIDIA_PKGS=(\(.*\))$/\1/p' /src/envs/debian-pc/bootstrap.sh)"
test -n "${pkgs}"
# shellcheck disable=SC2086 # 複数のパッケージ名に分割する
apt-get install -s -q --no-install-recommends ${pkgs} | grep -q "^Inst nvidia-kernel-open-dkms "
# MOK: GPU が無ければ何もしない
/src/envs/debian-pc/mok-enroll.sh | grep -q "NVIDIA GPU が無い"

# ローカル LLM: llama.cpp は GPU が無くても入る。モデルとサーバーは GPU が無ければ入れない
/opt/llama.cpp/current/llama-server --version
# サービスはルーターモード（モデルの切り替え）の引数を使う
/opt/llama.cpp/current/llama-server --help | grep -q -- "--models-preset PATH"
/opt/llama.cpp/current/llama-server --help | grep -q -- "--models-max N"
# llama-models.ini が参照するファイルと、tools.conf でダウンロードするファイルが一致すること
# （分割したモデルの 2 つ目以降は、llama-server が 1 つ目と同じディレクトリから読むので、ini には書かない）
ini="$(sed -nE 's#^(model|mmproj) = /var/lib/llama/models/##p' /src/envs/debian-pc/system/llama-models.ini | sort)"
conf="$(bash -c 'source /src/envs/debian-pc/tools.conf; for f in "${LLAMA_FILES[@]}"; do echo "${f%% *}"; done' \
  | grep -vE -- '-0000[2-9]-of-[0-9]{5}\.gguf$' | sort)"
test -n "${ini}"
test "${ini}" = "${conf}"
grep -q "モデルとサーバーは入れません" /tmp/bootstrap.log
# GPU が無いので nvidia-smi も無い。GPU の確認（ExecStartPre）だけを差し替えて検証する
sed 's|^ExecStartPre=/usr/bin/nvidia-smi .*|ExecStartPre=/usr/bin/true|' /src/envs/debian-pc/system/agent-env-llama.service > /tmp/agent-env-llama.service
grep -q '^ExecStartPre=/usr/bin/true$' /tmp/agent-env-llama.service
out="$(systemd-analyze verify /tmp/agent-env-llama.service 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
# チャットのツール（MCP）: ユニットと同じ設定で llama-server を llama ユーザーで起動し（モデルは読み込まない）、
# web_fetch を使えること、PC の中（127.0.0.1）には接続しないこと、別のオリジンのページからは使えないことを確かめる
grep -qx "$(sed -n 's/^WEBFETCH_SHA256=//p' /src/envs/debian-pc/tools.conf)" /usr/local/lib/agent-env/agent-env-webfetch.sha256
grep -q -- '--mcp-servers-config /etc/agent-env/llama-mcp.json$' /src/envs/debian-pc/system/agent-env-llama.service
printf 'version = 1\n[dummy]\nmodel = /nonexistent.gguf\n' > /tmp/llama-models.ini
runuser -u llama -- /opt/llama.cpp/current/llama-server --models-preset /tmp/llama-models.ini --host 127.0.0.1 --port 18081 \
  --mcp-servers-config /src/envs/debian-pc/system/llama-mcp.json > /tmp/llama-mcp.log 2>&1 &
llama_pid=$!
timeout 60 bash -c 'until curl -sf -o /dev/null http://127.0.0.1:18081/health; do sleep 0.5; done' || { cat /tmp/llama-mcp.log; exit 1; }
curl -sf http://127.0.0.1:18081/tools | jq -e 'any(.[]; .tool == "web_fetch")' > /dev/null
curl -s http://127.0.0.1:18081/tools -H 'Content-Type: application/json' -d '{"tool":"web_fetch","params":{"url":"http://127.0.0.1:18081/health"}}' |
  jq -e '.error | contains("not a public address")' > /dev/null
test "$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:18081/tools -H 'Origin: http://evil.example' -H 'Content-Type: application/json' -d '{}')" = 403
kill "${llama_pid}"
# GPU がある場合に入れる CUDA ランタイムの依存関係が解決できること
apt-get install -s -q --no-install-recommends cuda-cudart-13-5 libcublas-13-5 | grep -q "^Inst libcublas-13-5 "
# root 以外が書き換えられるファイルが無いこと（llama.cpp の配布物は 777 のディレクトリを含む）
test -z "$(find /opt/llama.cpp /etc/agent-env /etc/claude-code /etc/codex /usr/local/lib/agent-env /var/lib/agent-env -perm -o+w ! -type l)"
# 定期実行: automations.conf の一覧のタイマーが有効で、ユニットが正しいこと
test -L /etc/systemd/system/timers.target.wants/agent-env-automation-anthropic-blog.timer
grep -qx 'Unit=agent-env-automation@anthropic-blog.service' /etc/systemd/system/agent-env-automation-anthropic-blog.timer
grep -qx 'ExecStart=/src/automations/%i/run' /etc/systemd/system/agent-env-automation@.service
out="$(cd /etc/systemd/system && systemd-analyze verify agent-env-automation-anthropic-blog.timer agent-env-automation@anthropic-blog.service 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
test "$(stat -c '%a %U' /etc/agent-env/automations)" = "700 root"
# 一覧に無いタイマー（bootstrap を再実行する前に置いたもの）は消えている
test ! -e /etc/systemd/system/agent-env-automation-removed.timer
test ! -e /etc/systemd/system/timers.target.wants/agent-env-automation-removed.timer
