#!/usr/bin/env bash
# アラートの仕組みを、ログ・指標から Discord（の代わりの fake-discord.py）への通知まで通して確認する（サービスは monitoring-up が起動している）。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
set -euo pipefail

# notified <タイトル> <説明に含むべき文字列>: その通知が届くまで最大 60 秒待つ。届かなければ、届いた通知とログを表示して失敗する
notified() {
  for _ in $(seq 60); do
    if jq -e --arg t "$1" --arg d "$2" 'select(.embeds[0].title == $t and (.embeds[0].description | contains($d)))' \
      /tmp/mon/discord.jsonl > /dev/null 2>&1; then
      return 0
    fi
    sleep 1
  done
  echo "通知が届きません: $1 / $2" >&2
  cat /tmp/mon/discord.jsonl >&2 || true
  tail -n 20 /tmp/mon/agent-env-vmalert-*.log /tmp/mon/agent-env-alertmanager.service.log >&2
  return 1
}

# ログ: journald の形式（export）のログから journal のファイルを作り、systemd-journal-upload で送る。
# 送り先は bootstrap が置いた設定（/etc/systemd/journal-upload.conf.d/agent-env.conf）を使う
now="$(date +%s)000000"
entry() { printf '__REALTIME_TIMESTAMP=%s\n_BOOT_ID=%s\n_MACHINE_ID=%s\n_HOSTNAME=agent-box\n' "${now}" "${id}" "${id}"; printf '%s\n' "$@"; echo; }
id=0123456789abcdef0123456789abcdef
{
  entry _TRANSPORT=kernel SYSLOG_IDENTIFIER=kernel \
    "MESSAGE=agent-env-egress: IN= OUT=eth0 SRC=192.168.1.5 DST=192.168.1.1 LEN=60 PROTO=TCP SPT=40000 DPT=80 UID=1001 GID=1001"
  # エージェントが書いた偽のカーネルのログ（syslog から届く）は当たらない
  entry _TRANSPORT=syslog SYSLOG_IDENTIFIER=kernel "MESSAGE=agent-env-egress: DST=192.168.9.9 UID=6666 GID=6666"
  entry _TRANSPORT=syslog SYSLOG_IDENTIFIER=sshd-session \
    "MESSAGE=Accepted publickey for owner from 192.168.1.10 port 50000 ssh2: ED25519 SHA256:x"
  entry _TRANSPORT=syslog SYSLOG_IDENTIFIER=sshd-session "MESSAGE=Invalid user admin from 192.168.1.66 port 40001"
  entry _TRANSPORT=syslog SYSLOG_IDENTIFIER=sudo \
    "MESSAGE=   agent : user NOT in sudoers ; TTY=pts/1 ; PWD=/home/agent ; USER=root ; COMMAND=/usr/bin/id"
  entry _TRANSPORT=syslog SYSLOG_IDENTIFIER=sudo \
    "MESSAGE=   owner : TTY=pts/0 ; PWD=/home/owner ; USER=root ; COMMAND=/usr/bin/apt update"
  entry _TRANSPORT=syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:1): arch=c000003e syscall=257 success=yes auid=1000 uid=0 comm="vim" exe="/usr/bin/vim.basic" key="agent-env-sudo"'
  # パッケージの導入による書き換えは当たらない
  entry _TRANSPORT=syslog SYSLOG_IDENTIFIER=audisp-syslog \
    'MESSAGE=type=SYSCALL msg=audit(1.1:2): arch=c000003e syscall=257 success=yes auid=4294967295 uid=0 comm="dpkg" exe="/usr/bin/dpkg" key="agent-env-systemd"'
  entry _TRANSPORT=journal SYSLOG_IDENTIFIER=systemd _PID=1 "MESSAGE=apt-daily-upgrade.service: Failed with result 'exit-code'."
} > /tmp/alerts.export
rm -f /tmp/alerts.journal
/usr/lib/systemd/systemd-journal-remote --output=/tmp/alerts.journal /tmp/alerts.export
timeout 30 /usr/lib/systemd/systemd-journal-upload --follow=no --file=/tmp/alerts.journal

notified "エージェントが LAN・tailnet の機器に接続しようとしました" "UID 1001 から 192.168.1.1 へ"
notified "SSH でログインがありました" "owner（192.168.1.10 から、publickey）"
notified "SSH の認証に失敗した接続がありました" "192.168.1.66 から"
notified "sudo・su に失敗しました" "agent: 1 回"
notified "sudo で root としてコマンドが実行されました" "owner: 1 回"
notified "監視しているファイルが書き換えられました" "agent-env-sudo: /usr/bin/vim.basic"
notified "サービスが失敗しました" "apt-daily-upgrade.service"
if grep -qE '192\.168\.9\.9|/usr/bin/dpkg' /tmp/mon/discord.jsonl; then
  echo "当たらないはずのログが通知されました" >&2
  cat /tmp/mon/discord.jsonl >&2
  exit 1
fi

# 指標: agent が PC の外から接続できるポートで待ち受けると、agent-env-security-metrics の指標からアラートになる
runuser -u agent -- python3 -m http.server -b 0.0.0.0 18083 > /dev/null 2>&1 &
timeout 30 bash -c 'until (exec 3<>/dev/tcp/127.0.0.1/18083) 2> /dev/null; do sleep 0.5; done'
/usr/local/libexec/agent-env/security-metrics.sh /var/lib/agent-env/node-exporter/security.prom
grep -qx 'agent_env_listen_socket{proto="tcp",addr="0.0.0.0",port="18083",user="agent"} 1' \
  /var/lib/agent-env/node-exporter/security.prom
grep -qx 'agent_env_reboot_pending_seconds 0' /var/lib/agent-env/node-exporter/security.prom
notified "PC の外から接続できるポートが開いています" "agent が tcp 0.0.0.0:18083 で待ち受けています"
kill $!

# Alertmanager はほかの Alertmanager と同期しない（9094 番で待ち受けない）
if ss -Hltn | grep -q ':9094 '; then exit 1; fi
