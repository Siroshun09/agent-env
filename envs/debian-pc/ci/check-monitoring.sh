#!/usr/bin/env bash
# 監視のユニットと動作を確認する（サービスは monitoring-up が起動している）。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
# mon_units は lib-services.sh が定義する（shellcheck は動的な source を追えない）
# shellcheck disable=SC2154
set -euo pipefail
# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

# 監視: tools.conf のバージョンが入り、ユニットが正しく、どれも外部と通信できない設定であること
bash -c 'source /src/envs/debian-pc/tools.conf
  /usr/local/bin/node_exporter --version 2>&1 | grep -q "version ${NODE_EXPORTER_VERSION#v} "
  /usr/local/bin/victoria-metrics -version | grep -q -- "-tags-${VICTORIA_METRICS_VERSION}-"
  /usr/local/bin/victoria-logs -version | grep -q -- "-tags-${VICTORIA_LOGS_VERSION}-"
  /usr/local/bin/vmalert -version | grep -q -- "-tags-${VMUTILS_VERSION}-"
  /usr/local/bin/alertmanager --version 2>&1 | grep -q "version ${ALERTMANAGER_VERSION#v} "'
grep -q "NVIDIA の GPU が無いので、GPU の指標は取りません" /tmp/bootstrap.log
for u in "${mon_units[@]}"; do
  test -L "/etc/systemd/system/multi-user.target.wants/${u}"
  grep -qx 'IPAddressDeny=any' "/etc/systemd/system/${u}"
done
grep -qx 'PrivateNetwork=yes' /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.service
# Alertmanager は Discord に送るので外と通信できる。Webhook の URL が無ければ起動しない
test -L /etc/systemd/system/multi-user.target.wants/agent-env-alertmanager.service
grep -qx 'ConditionPathExists=/etc/agent-env/alert-discord-webhook' /etc/systemd/system/agent-env-alertmanager.service
grep -q "アラートの通知先がありません" /tmp/bootstrap.log
# 外から接続できるポートと再起動待ちの指標。システムのログの送信（systemd-journal-upload）は PC 内にだけ送る
test -L /etc/systemd/system/timers.target.wants/agent-env-security-metrics.timer
test -L /etc/systemd/system/multi-user.target.wants/systemd-journal-upload.service
grep -qx 'URL=http://127.0.0.1:9429/insert/journald' /etc/systemd/journal-upload.conf.d/agent-env.conf
grep -qx 'IPAddressDeny=any' /etc/systemd/system/systemd-journal-upload.service.d/agent-env.conf
grep -qx 'StartLimitIntervalSec=0' /etc/systemd/system/systemd-journal-upload.service.d/agent-env.conf
# 書き換えの記録（auditd）。コンテナでは読み込めないので、配置と journald への送信の設定だけを確かめる
cmp /src/envs/debian-pc/system/audit/agent-env.rules /etc/audit/rules.d/agent-env.rules
grep -qx 'active = yes' /etc/audit/plugins.d/agent-env-syslog.conf
test -x "$(sed -n 's/^path = //p' /etc/audit/plugins.d/agent-env-syslog.conf)"
test -d /home/agent/.config/systemd/user
sed 's|^ExecStart=/usr/local/libexec/agent-env/gpu-metrics.sh |ExecStart=/src/envs/debian-pc/system/monitoring/gpu-metrics.sh |' \
  /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.service > /tmp/agent-env-gpu-metrics.service
cp /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.timer /tmp/
# systemd-journal-upload.service は Debian のユニットで、man ページへのリンクを持つ（コンテナには man が無いので調べない）
out="$(cd /etc/systemd/system && systemd-analyze verify --man=no "${mon_units[@]}" agent-env-alertmanager.service \
  agent-env-security-metrics.service agent-env-security-metrics.timer systemd-journal-upload.service \
  /tmp/agent-env-gpu-metrics.service /tmp/agent-env-gpu-metrics.timer 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
test "$(stat -c '%a %U' /etc/agent-env/monitoring-admin.key)" = "600 root"
key="$(cat /etc/agent-env/monitoring-admin.key)"
test "${#key}" = 64
# llama-server の指標を取るモデルと、llama-models.ini のモデルが一致すること。llama-server は指標を提供すること
test "$(sed -n 's/.*labels: {model: \(.*\)}$/\1/p' /etc/agent-env/monitoring/scrape.yml | sort)" = \
  "$(sed -n 's/^\[\(.*\)\]$/\1/p' /src/envs/debian-pc/system/llama-models.ini | sort)"
grep -qE -- ' --metrics( |$)' /src/envs/debian-pc/system/agent-env-llama.service
grep -qx 'gpu_up 1' /var/lib/agent-env/node-exporter/gpu.prom
grep -qx 'gpu_memory_used_bytes{gpu="0",name="Fake GPU"} 6420430848' /var/lib/agent-env/node-exporter/gpu.prom
if grep -q '^gpu_fan_percent' /var/lib/agent-env/node-exporter/gpu.prom; then exit 1; fi
# （curl … | grep -q だと、grep が先に終わったときに curl が失敗し、pipefail で失敗になるので、変数に受けてから調べる）
metrics="$(curl -s http://127.0.0.1:9100/metrics)"
grep -q '^gpu_up 1$' <<< "${metrics}"
grep -q '^node_filesystem_avail_bytes{' <<< "${metrics}"
# VictoriaMetrics が node_exporter から取得できること
wait_query vm_query 'up{job="node"} == 1' '"job":"node"'
# 削除などの管理用 API は鍵が必要
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST 'http://127.0.0.1:8428/api/v1/admin/tsdb/delete_series?match[]=x')" = 401
test "$(curl -s -o /dev/null -w '%{http_code}' -X POST "http://127.0.0.1:8428/api/v1/admin/tsdb/delete_series?match[]=x&authKey=${key}")" = 204
test "$(curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1:8428/debug/pprof/')" = 401
test "$(curl -s -o /dev/null -w '%{http_code}' 'http://127.0.0.1:9428/delete/run_task?filter=x')" = 401
