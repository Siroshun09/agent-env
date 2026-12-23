#!/usr/bin/env bash
# アラートの仕組みを、ログ・指標から Discord（の代わりの fake-discord.py）への通知まで通して確認する（サービスは monitoring-up が起動している）。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

# notified <タイトル> <説明に含むべき文字列>: その通知が届くまで最大 90 秒待つ。
# 届かなければ、届いた通知とログを表示して失敗する
notified() {
  for _ in $(seq 90); do
    if jq -se --arg t "$1" --arg d "$2" \
      'any(.[]; .embeds[0].title == $t and (.embeds[0].description | contains($d)))' \
      /tmp/mon/discord.jsonl > /dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "通知が届きません: $1 / $2" >&2
  cat /tmp/mon/discord.jsonl >&2 || true
  tail -n 20 /tmp/mon/agent-env-vmalert-*.log /tmp/mon/agent-env-alertmanager.service.log >&2
  scrape_status 842
  return 1
}

# システムのログがまだ届いていないので、そのアラートが起きている（CI では 5 分待たずに起きる。lib-services.sh の mon_init）
notified "システムのログが届いていません" "直近 10 分に 1 件も届いていません"

# ログ: journald の形式（export）のログから journal のファイルを作り、systemd-journal-upload で送る。
# 送り先は bootstrap が置いた設定（/etc/systemd/journal-upload.conf.d/agent-env.conf）を使う。
# entry <フィールド>...: 1 件のログ。時刻は ts（マイクロ秒。既定は今）
now="$(date +%s)000000"
id=0123456789abcdef0123456789abcdef
entry() {
  printf '__REALTIME_TIMESTAMP=%s\n_BOOT_ID=%s\n_MACHINE_ID=%s\n_HOSTNAME=agent-box\n' "${ts:-${now}}" "${id}" "${id}"
  printf '%s\n' "$@"
  echo
}
{
  entry _TRANSPORT=kernel SYSLOG_IDENTIFIER=kernel \
    "MESSAGE=agent-env-egress: IN= OUT=eth0 SRC=192.168.1.5 DST=192.168.1.1 LEN=60 PROTO=TCP SPT=40000 DPT=80 UID=1001 GID=1001"
  # 同じユーザー・接続元の SSH のログインが 2 分前に 1 回、今 2 回（同じ分）。どれも通知する
  ts="$(( $(date +%s) - 120 ))000000" entry _TRANSPORT=syslog _UID=0 _EXE=/usr/lib/openssh/sshd-session SYSLOG_IDENTIFIER=sshd-session \
    "MESSAGE=Accepted publickey for owner from 192.168.1.10 port 50000 ssh2: ED25519 SHA256:x"
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/lib/openssh/sshd-session SYSLOG_IDENTIFIER=sshd-session \
    "MESSAGE=Accepted publickey for owner from 192.168.1.10 port 50001 ssh2: ED25519 SHA256:x"
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/lib/openssh/sshd-session SYSLOG_IDENTIFIER=sshd-session \
    "MESSAGE=Accepted publickey for owner from 192.168.1.10 port 50002 ssh2: ED25519 SHA256:x"
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/lib/openssh/sshd-session SYSLOG_IDENTIFIER=sshd-session \
    "MESSAGE=Invalid user admin from 192.168.1.66 port 40001"
  # sudo のログを書くときのユーザーは、実行したユーザーのこともある（実行ファイルで確かめる）
  entry _TRANSPORT=syslog _UID=1001 _EXE=/usr/bin/sudo SYSLOG_IDENTIFIER=sudo \
    "MESSAGE=   agent : user NOT in sudoers ; TTY=pts/1 ; PWD=/home/agent ; USER=root ; COMMAND=/usr/bin/id"
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/bin/sudo SYSLOG_IDENTIFIER=sudo \
    "MESSAGE=   owner : TTY=pts/0 ; PWD=/home/owner ; USER=root ; COMMAND=/usr/bin/apt update"
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/sbin/audisp-syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:1): arch=c000003e syscall=257 success=yes auid=4294967295 uid=0 comm="vim" exe="/usr/bin/vim.basic" key="agent-env-sudo"'
  # owner のまま（sudo なしで）書き換えた
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/sbin/audisp-syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:4): arch=c000003e syscall=257 success=yes auid=1000 uid=1000 comm="cp" exe="/usr/bin/cp" key="agent-env-ssh"'
  # root 以外の chmod は通知する（ログインしていなくても）
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/sbin/audisp-syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:6): arch=c000003e syscall=268 success=no auid=4294967295 uid=1001 comm="chmod" exe="/usr/bin/chmod" key="agent-env-pam"'
  entry _TRANSPORT=journal _UID=0 _PID=1 SYSLOG_IDENTIFIER=systemd "MESSAGE=apt-daily-upgrade.service: Failed with result 'exit-code'."

  # 以下は当たらない（通知に 192.168.9.9 も spoof も dpkg も含まれない）。
  # エージェントが書いた偽のログ: カーネルのふり（syslog から届く）、sshd・sudo・auditd・systemd のふり（root でない）
  entry _TRANSPORT=syslog _UID=1001 SYSLOG_IDENTIFIER=kernel "MESSAGE=agent-env-egress: DST=192.168.9.9 UID=6666 GID=6666"
  entry _TRANSPORT=syslog _UID=1001 _EXE=/usr/bin/logger SYSLOG_IDENTIFIER=sshd-session \
    "MESSAGE=Accepted publickey for spoof from 192.168.9.9 port 50000 ssh2: ED25519 SHA256:x"
  # sshd を agent として起動しても root にはならない
  entry _TRANSPORT=syslog _UID=1001 _EXE=/usr/sbin/sshd SYSLOG_IDENTIFIER=sshd \
    "MESSAGE=Invalid user spoof from 192.168.9.9 port 40001"
  entry _TRANSPORT=syslog _UID=1001 _EXE=/usr/bin/logger SYSLOG_IDENTIFIER=sudo \
    "MESSAGE=   spoof : TTY=pts/0 ; PWD=/home/agent ; USER=root ; COMMAND=/usr/bin/id"
  entry _TRANSPORT=syslog _UID=1001 _EXE=/usr/bin/logger SYSLOG_IDENTIFIER=sudo \
    "MESSAGE=   spoof : user NOT in sudoers ; TTY=pts/1 ; PWD=/home/agent ; USER=root ; COMMAND=/usr/bin/id"
  entry _TRANSPORT=syslog _UID=1001 _EXE=/usr/bin/logger SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:3): arch=c000003e syscall=257 success=yes auid=1001 uid=1001 comm="x" exe="/tmp/spoof" key="agent-env-sudo"'
  entry _TRANSPORT=journal _UID=1001 _PID=4242 SYSLOG_IDENTIFIER=systemd "MESSAGE=spoof.service: Failed with result 'exit-code'."
  # パッケージの導入による書き換えと、owner が sudo で root として行った書き換え（apply.sh の bootstrap など）
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/sbin/audisp-syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:5): arch=c000003e syscall=257 success=yes auid=1000 uid=0 comm="install" exe="/usr/bin/install" key="agent-env-systemd"'
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/sbin/audisp-syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:2): arch=c000003e syscall=257 success=yes auid=4294967295 uid=0 comm="dpkg" exe="/usr/bin/dpkg" key="agent-env-systemd"'
  # パッケージの更新の後処理（sudo の postinst の chown・chmod）。自動更新はログインしていない root で動く
  entry _TRANSPORT=syslog _UID=0 _EXE=/usr/sbin/audisp-syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:7): arch=c000003e syscall=260 success=yes auid=4294967295 uid=0 comm="chown" exe="/usr/bin/chown" key="agent-env-accounts"'
} > /tmp/alerts.export
rm -f /tmp/alerts.journal
/usr/lib/systemd/systemd-journal-remote --output=/tmp/alerts.journal /tmp/alerts.export
timeout 30 /usr/lib/systemd/systemd-journal-upload --follow=no --file=/tmp/alerts.journal

notified "エージェントが LAN・tailnet の機器に接続しようとしました" "UID 1001 から 192.168.1.1 へ"
# 同じユーザー・接続元の 3 回の SSH のログインは、どれも通知される
for port in 50000 50001 50002; do
  notified "SSH でログインがありました" "owner（192.168.1.10 のポート ${port} から、publickey）"
done
notified "SSH の認証に失敗した接続がありました" "192.168.1.66 から"
notified "sudo・su に失敗しました" "agent: 1 回"
notified "sudo で root としてコマンドが実行されました" "owner: 1 回"
notified "監視しているファイルが書き換えられました" "agent-env-sudo: /usr/bin/vim.basic"
notified "監視しているファイルが書き換えられました" "agent-env-ssh: /usr/bin/cp（auid 1000"
notified "監視しているファイルが書き換えられました" "agent-env-pam: /usr/bin/chmod"
notified "サービスが失敗しました" "apt-daily-upgrade.service"
notified "解消: システムのログが届いていません" "直近 10 分に 1 件も届いていません"

# 指標: agent が画面用の VictoriaMetrics に書いた偽の指標は、アラートの判定には使われない（アラート用は別。egress で接続できない）
runuser -u agent -- curl -sf --data-binary 'agent_env_reboot_pending_seconds{job="node"} 999999999' \
  http://127.0.0.1:8428/api/v1/import/prometheus
/usr/local/libexec/agent-env/security-metrics.sh /var/lib/agent-env/node-exporter/security.prom
grep -qx 'agent_env_reboot_pending_seconds 0' /var/lib/agent-env/node-exporter/security.prom
# 判定（2 秒ごと）と通知（group_wait 1 秒）が何度か回るのを待ってから、届いていないことを確かめる
sleep 10

if grep -qE '192\.168\.9\.9|spoof|再起動待ち|/usr/bin/dpkg|/usr/bin/install|/usr/bin/chown' /tmp/mon/discord.jsonl; then
  echo "当たらないはずのログ・指標が通知されました" >&2
  cat /tmp/mon/discord.jsonl >&2
  exit 1
fi

# Alertmanager はほかの Alertmanager と同期しない（9094 番で待ち受けない）
if ss -Hltn | grep -q ':9094 '; then exit 1; fi
