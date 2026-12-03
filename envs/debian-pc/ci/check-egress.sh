#!/usr/bin/env bash
# agent と llama から LAN・tailnet への通信を止めるファイアウォールを確認する。
# Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
set -euo pipefail

# agent と llama から LAN・tailnet への通信を止めるファイアウォール。ユニットを検証し、ルールを読み込んで、
# agent と llama は LAN の宛先に接続できず（すぐ拒否される）、PC の中には接続でき、root は止めないことを確かめる
out="$(cd /etc/systemd/system && systemd-analyze verify agent-env-egress.service 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
test -L /etc/systemd/system/sysinit.target.wants/agent-env-egress.service
nft -f /etc/agent-env/egress.nft
nft -f /etc/agent-env/egress.nft
for u in agent llama; do
  for dst in 192.168.255.1 100.100.100.100; do
    if runuser -u "${u}" -- timeout 5 bash -c "exec 3<>/dev/tcp/${dst}/80" 2> /tmp/egress.err; then exit 1; fi
    grep -q "Connection refused" /tmp/egress.err || { echo "${u} -> ${dst}"; cat /tmp/egress.err; nft list table inet agent_env_egress; exit 1; }
  done
done
# root はつながるか、応答が無くて時間切れになる（CI の環境しだい）
timeout 5 bash -c "exec 3<>/dev/tcp/192.168.255.1/80" 2> /tmp/egress.err || true
if grep -q "Connection refused" /tmp/egress.err; then echo "root -> 192.168.255.1"; exit 1; fi
# アラートの仕組み（monitoring-up が起動している）には、root はつながり、agent と llama はすぐ拒否される
for port in 8429 8880 8881 9093 9429; do
  bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}"
  for u in agent llama; do
    if runuser -u "${u}" -- timeout 5 bash -c "exec 3<>/dev/tcp/127.0.0.1/${port}" 2> /tmp/egress.err; then
      echo "${u} -> 127.0.0.1:${port}"; exit 1
    fi
    grep -q "Connection refused" /tmp/egress.err || { echo "${u} -> 127.0.0.1:${port}"; cat /tmp/egress.err; exit 1; }
  done
done
python3 -m http.server -b 127.0.0.1 18080 > /dev/null 2>&1 &
timeout 30 bash -c 'until (exec 3<>/dev/tcp/127.0.0.1/18080) 2> /dev/null; do sleep 0.5; done'
runuser -u agent -- bash -c "exec 3<>/dev/tcp/127.0.0.1/18080"
kill $!
nft delete table inet agent_env_egress
