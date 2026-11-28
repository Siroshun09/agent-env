#!/usr/bin/env bash
# GitHub のトークンの使い分けと、pre-push フックを確認する。
# Debian 13 コンテナ内で root として実行する（run-bootstrap-checks.sh が bootstrap の後に呼ぶ）。
# su - agent -c の中身は agent のシェルで展開するので、単一引用符で渡す
# shellcheck disable=SC2016
set -euo pipefail

# GitHub のトークンの使い分け: git は URL の持ち主、gh は操作対象のリポジトリの持ち主のトークンを使う
test "$(command -v gh)" = /usr/local/bin/gh
su - agent -c '
  set -eu
  echo tok-alice | agent-env-github-token set Alice
  echo tok-org | agent-env-github-token set my-org
  test "$(stat -c %a ~/.config/agent-env/github-tokens ~/.config/agent-env/github-tokens/alice | tr "\n" " ")" = "700 600 "
  cred() { printf "protocol=https\nhost=github.com\npath=%s\n\n" "$1" | GIT_TERMINAL_PROMPT=0 git credential fill | sed -n "s/^password=//p"; }
  test "$(cred alice/repo.git)" = tok-alice
  test "$(cred My-Org/repo.git)" = tok-org
  # トークンの無い持ち主では、後続の helper（以前の gh auth setup-git など）を使わない
  git config --global credential.https://github.com.helper "!f() { echo password=stale; }; f"
  if printf "protocol=https\nhost=github.com\npath=unknown/repo.git\n\n" | GIT_TERMINAL_PROMPT=0 git credential fill; then exit 1; fi
  test "$(cred alice/repo.git)" = tok-alice
  git config --global --unset credential.https://github.com.helper
  r="$(mktemp -d)" && cd "${r}" && git init -q
  git remote add origin https://github.com/my-org/repo.git
  test "$(gh auth token)" = tok-org
  git remote set-url origin git@github.com:Alice/repo.git
  test "$(gh auth token)" = tok-alice
  # SSH の URL は HTTPS に読み替える
  test "$(git remote get-url origin)" = https://github.com/Alice/repo.git
  git remote set-url origin ssh://git@github.com/Alice/repo.git
  test "$(git remote get-url origin)" = https://github.com/Alice/repo.git
  test "$(gh auth token)" = tok-alice
  # gh repo set-default の設定を優先する
  git remote add upstream https://github.com/my-org/repo.git
  test "$(gh auth token)" = tok-org
  git config remote.origin.gh-resolved base
  test "$(gh auth token)" = tok-alice
  # 引数で指定したリポジトリは、GH_REPO やリモートより優先する（通信しないよう、実行する gh を差し替えて確認する）
  printf "#!/bin/sh\necho \"\${GH_TOKEN:-none}\"\n" > ~/fake-gh && chmod +x ~/fake-gh
  sed "s|^real=.*|real=${HOME}/fake-gh|" /usr/local/bin/gh > ~/gh-test && chmod +x ~/gh-test
  t() { test "$(~/gh-test "$@" 2>/dev/null)" = "${want}"; }
  want=tok-org && GH_REPO=Alice/repo t repo view my-org/repo
  GH_REPO=Alice/repo t api repos/my-org/repo
  GH_REPO=Alice/repo t api -X GET orgs/my-org/repos
  t repo list --limit 10 my-org
  t repo clone -u up my-org/repo -- --depth 1
  want=tok-alice && GH_REPO=Alice/repo t repo view
  GH_REPO=Alice/repo t api "repos/{owner}/{repo}"
  # upstream、github、origin 以外のリモートも、github.com を指す最初のものを使う
  git config --unset remote.origin.gh-resolved
  git remote remove origin && git remote set-url upstream https://gitlab.com/x/y.git
  git remote add work https://github.com/my-org/repo.git
  want=tok-org && t pr list
  rm ~/fake-gh ~/gh-test
  # 持ち主がわからず、トークンが複数ある場合は、gh に保存済みの認証情報も使わない
  mkdir -p ~/.config/gh && printf "github.com:\n    oauth_token: stale\n    user: x\n" > ~/.config/gh/hosts.yml
  cd / && if gh auth token; then exit 1; fi
  if gh auth login --with-token < /dev/null; then exit 1; fi
'
# デフォルトブランチへの force push と削除は、pre-push フックが止める（リモートはローカルの bare リポジトリで代用する）
su - agent -c '
  set -eu
  cd "$(mktemp -d)"
  git init -q --bare -b main remote.git && git clone -q remote.git w 2> /dev/null && cd w
  git config user.email a@example.com && git config user.name a
  git commit -q --allow-empty -m 1 && git push -q origin main
  git commit -q --allow-empty -m 2 && git push -q origin main
  git switch -q -c feature && git push -q origin feature
  git commit -q --amend --allow-empty -m 2b && git push -q -f origin feature
  git switch -q main && git reset -q --hard HEAD~1
  if git push -q -f origin main; then exit 1; fi
  if git push -q --force-with-lease origin main; then exit 1; fi
  if git push -q origin +HEAD:main; then exit 1; fi
  if git push -q origin :main; then exit 1; fi
  git push -q origin :feature
  # デフォルトブランチが main 以外の場合
  git -C ../remote.git symbolic-ref HEAD refs/heads/feature && git push -q origin HEAD:feature
  git push -q -f origin main
  if git push -q -f origin "$(git commit-tree -m x "$(git write-tree)")":refs/heads/feature; then exit 1; fi
  # リポジトリ自身のフックも実行する
  printf "#!/bin/sh\necho repo-pre-commit > /tmp/hook.log\n" > .git/hooks/pre-commit
  printf "#!/bin/sh\ncat >> /tmp/hook.log\nexit 1\n" > .git/hooks/pre-push
  chmod +x .git/hooks/pre-commit .git/hooks/pre-push
  git commit -q --allow-empty -m 3 && test "$(cat /tmp/hook.log)" = repo-pre-commit
  if git push -q origin main; then exit 1; fi
  grep -q " refs/heads/main " /tmp/hook.log && rm /tmp/hook.log
'
