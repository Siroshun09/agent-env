#!/usr/bin/env bash
# 監視（VictoriaMetrics・VictoriaLogs・node_exporter・GPU の指標）のユニットと動作を確認する。
# Debian 13 コンテナ内で root として実行する（run-bootstrap-checks.sh が bootstrap の後に呼ぶ）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

# 監視: tools.conf のバージョンが入り、ユニットが正しく、どれも外部と通信できない設定であること
bash -c 'source /src/envs/debian-pc/tools.conf
  /usr/local/bin/node_exporter --version 2>&1 | grep -q "version ${NODE_EXPORTER_VERSION#v} "
  /usr/local/bin/victoria-metrics -version | grep -q -- "-tags-${VICTORIA_METRICS_VERSION}-"
  /usr/local/bin/victoria-logs -version | grep -q -- "-tags-${VICTORIA_LOGS_VERSION}-"'
grep -q "NVIDIA の GPU が無いので、GPU の指標は取りません" /tmp/bootstrap.log
mon_units=(agent-env-victoriametrics.service agent-env-victorialogs.service agent-env-node-exporter.service)
for u in "${mon_units[@]}"; do
  test -L "/etc/systemd/system/multi-user.target.wants/${u}"
  grep -qx 'IPAddressDeny=any' "/etc/systemd/system/${u}"
done
grep -qx 'PrivateNetwork=yes' /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.service
sed 's|^ExecStart=/usr/local/libexec/agent-env/gpu-metrics.sh |ExecStart=/src/envs/debian-pc/system/monitoring/gpu-metrics.sh |' \
  /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.service > /tmp/agent-env-gpu-metrics.service
cp /src/envs/debian-pc/system/monitoring/agent-env-gpu-metrics.timer /tmp/
out="$(cd /etc/systemd/system && systemd-analyze verify "${mon_units[@]}" /tmp/agent-env-gpu-metrics.service /tmp/agent-env-gpu-metrics.timer 2>&1)"
if [ -n "${out}" ]; then echo "${out}"; exit 1; fi
test "$(stat -c '%a %U' /etc/agent-env/monitoring-admin.key)" = "600 root"
key="$(cat /etc/agent-env/monitoring-admin.key)"
test "${#key}" = 64
mon_init
# llama-server の指標を取るモデルと、llama-models.ini のモデルが一致すること。llama-server は指標を提供すること
test "$(sed -n 's/.*labels: {model: \(.*\)}$/\1/p' /etc/agent-env/monitoring/scrape.yml | sort)" = \
  "$(sed -n 's/^\[\(.*\)\]$/\1/p' /src/envs/debian-pc/system/llama-models.ini | sort)"
grep -q -- ' --metrics$' /src/envs/debian-pc/system/agent-env-llama.service
# GPU の指標（nvidia-smi は偽物に差し替える）
fake="$(mktemp -d)"
printf '#!/bin/sh\necho "0, Fake GPU, 37, 12, 6123, 8151, 45.67, 52, [N/A], 2610"\n' > "${fake}/nvidia-smi"
chmod +x "${fake}/nvidia-smi"
PATH="${fake}:${PATH}" /src/envs/debian-pc/system/monitoring/gpu-metrics.sh /var/lib/agent-env/node-exporter/gpu.prom
grep -qx 'gpu_up 1' /var/lib/agent-env/node-exporter/gpu.prom
grep -qx 'gpu_memory_used_bytes{gpu="0",name="Fake GPU"} 6420430848' /var/lib/agent-env/node-exporter/gpu.prom
if grep -q '^gpu_fan_percent' /var/lib/agent-env/node-exporter/gpu.prom; then exit 1; fi
for u in "${mon_units[@]}"; do run_unit "${u}"; done
wait_url http://127.0.0.1:8428/health http://127.0.0.1:9428/health http://127.0.0.1:9100/metrics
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
