#!/usr/bin/env bash
# 監視のサービス（VictoriaMetrics・VictoriaLogs・node_exporter）を、ユニットの ExecStart で起動する。以降の検査（monitoring・gateway・llm）が共有する。
# bootstrap 済みの Debian 13 コンテナ内で root として実行する（container.sh check <名前> から呼ばれる）。
# terminal.env は bootstrap が作るので、shellcheck からは見えない
# shellcheck disable=SC1091
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/lib-services.sh"

mon_init
# GPU の指標（nvidia-smi は偽物に差し替える）
fake="$(mktemp -d)"
printf '#!/bin/sh\necho "0, Fake GPU, 37, 12, 6123, 8151, 45.67, 52, [N/A], 2610"\n' > "${fake}/nvidia-smi"
chmod +x "${fake}/nvidia-smi"
PATH="${fake}:${PATH}" /src/envs/debian-pc/system/monitoring/gpu-metrics.sh /var/lib/agent-env/node-exporter/gpu.prom
for u in "${mon_units[@]}"; do run_unit "${u}"; done
wait_url http://127.0.0.1:8428/health http://127.0.0.1:9428/health http://127.0.0.1:9100/metrics
