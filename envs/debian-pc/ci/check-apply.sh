#!/usr/bin/env bash
# apply.sh（手動反映）の動作を確認する。
# Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
set -euo pipefail

# apply.sh: GitHub の代わりにローカルの bare リポジトリを origin にする
git config --global user.name ci && git config --global user.email ci@example.invalid
git config --global init.defaultBranch main
cp -r /src /work && rm -rf /work/.git && git -C /work init -q && git -C /work add -A && git -C /work commit -qm base
git init -q --bare /remote.git && git -C /work push -q /remote.git main
git clone -q /remote.git /opt/agent-env
# 反映するコミットは、差分がページャの 1 画面に収まらない大きさにする（下の「承認する」で、ページャを途中で閉じる）
seq 100000 > /work/ci-large.txt
git -C /work add ci-large.txt && git -C /work commit -qm next && git -C /work push -q /remote.git main
apply=/opt/agent-env/envs/debian-pc/apply.sh
base="$(git -C /opt/agent-env rev-parse HEAD)"
next="$(git -C /work rev-parse HEAD)"
export GIT_PAGER=cat
# 非対話: 失敗し、何も変えない
if "${apply}" < /dev/null; then exit 1; fi
test "$(git -C /opt/agent-env rev-parse HEAD)" = "${base}"
# 初回セットアップが完了していない: 失敗し、何も変えない
if printf 'yes\n' | script -qec "${apply}" /dev/null; then exit 1; fi
test "$(git -C /opt/agent-env rev-parse HEAD)" = "${base}"
mkdir -p /var/lib/agent-env && touch /var/lib/agent-env/firstboot.done
# 別の apply.sh が実行中（ロック取得中）: 失敗し、何も変えない
if printf 'yes\n' | flock /run/agent-env-apply.lock script -qec "${apply}" /dev/null; then exit 1; fi
test "$(git -C /opt/agent-env rev-parse HEAD)" = "${base}"
# main 以外のブランチ: 失敗し、何も変えない
git -C /opt/agent-env switch -q -c other
if printf 'yes\n' | script -qec "${apply}" /dev/null; then exit 1; fi
test "$(git -C /opt/agent-env rev-parse HEAD)" = "${base}"
git -C /opt/agent-env switch -q main
# 承認しない: 失敗し、何も変えない
if printf 'no\n' | script -qec "${apply}" /dev/null > out.txt; then exit 1; fi
grep -q "${next}" out.txt
test "$(git -C /opt/agent-env rev-parse HEAD)" = "${base}"
test ! -e /var/log/agent-env/apply.log
# 承認する: 反映して bootstrap を実行し、ログに残す。差分のページャを途中で閉じても（1 行で終わるページャ）、承認に進む
printf 'yes\n' | GIT_PAGER='head -n 1' script -qec "${apply}" /dev/null
test "$(git -C /opt/agent-env rev-parse HEAD)" = "${next}"
grep -q "START ${base} -> ${next}" /var/log/agent-env/apply.log
grep -q "OK ${next}" /var/log/agent-env/apply.log
# bootstrap が失敗するコミット: 失敗として終了し、失敗したコミットをログに残す
echo no-such-package-agent-env >> /work/envs/debian-pc/packages.txt
git -C /work commit -qam broken && git -C /work push -q /remote.git main
broken="$(git -C /work rev-parse HEAD)"
if printf 'yes\n' | script -qec "${apply}" /dev/null; then exit 1; fi
grep -q "NG ${broken}" /var/log/agent-env/apply.log
