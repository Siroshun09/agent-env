#!/usr/bin/env bash
# 監視のサービスを、systemd の代わりにユニットの ExecStart で起動して調べるための関数（check-monitoring.sh などが source する）。

# 監視のユニットのうち、PC の外と通信しないもの（check-*.sh が使う）。Alertmanager は Discord に送るので別に扱う
# shellcheck disable=SC2034
mon_units=(agent-env-victoriametrics.service agent-env-victorialogs.service agent-env-node-exporter.service
  agent-env-victoriametrics-system.service agent-env-victorialogs-system.service agent-env-vmalert-metrics.service
  agent-env-vmalert-logs.service)

# mon_init: 起動に必要なファイルを /tmp/mon に用意する（%S と %d の置き換え先と、VictoriaMetrics・vmalert・Alertmanager の設定）。
# VictoriaMetrics の設定は、取得の間隔だけを 30 秒から 2 秒に短くしたものを使う（最初の取得までの待ちを短くするため）。
# Alertmanager は、通知をまとめるための待ちを短くし、Discord の代わりに偽の Webhook（fake-discord.py、127.0.0.1:18090）に送る
mon_init() {
  mkdir -p /tmp/mon/state /tmp/mon/cred
  cp /etc/agent-env/monitoring-admin.key /tmp/mon/cred/admin-key
  sed 's/^  scrape_interval: 30s$/  scrape_interval: 2s/' /etc/agent-env/monitoring/scrape.yml > /tmp/mon/scrape.yml
  grep -qx '  scrape_interval: 2s' /tmp/mon/scrape.yml
  echo http://127.0.0.1:18090/webhook > /tmp/mon/cred/discord-webhook
  # 通知をまとめるための待ち（最初の通知までの 10 秒と、続きや解消の通知までの 1 分）も短くする
  sed -e 's|/run/credentials/agent-env-alertmanager.service/|/tmp/mon/cred/|' \
    -e 's/^  group_wait: 10s$/  group_wait: 1s/' -e 's/^  group_interval: 1m$/  group_interval: 2s/' \
    /etc/agent-env/monitoring/alertmanager.yml > /tmp/mon/alertmanager.yml
  grep -q '/tmp/mon/cred/discord-webhook' /tmp/mon/alertmanager.yml
  grep -qx '  group_wait: 1s' /tmp/mon/alertmanager.yml
  grep -qx '  group_interval: 2s' /tmp/mon/alertmanager.yml
  # システムのログが届かないアラート（SystemLogsStalled）は、5 分待たずに起きるようにする
  sed 's/^        for: 5m$/        for: 0s/' /etc/agent-env/monitoring/alerts-logs.yml > /tmp/mon/alerts-logs.yml
  grep -qx '        for: 0s' /tmp/mon/alerts-logs.yml
  chown -R nobody /tmp/mon
}

# run_unit <ユニット名>: ユニットの ExecStart をそのまま nobody で、バックグラウンドで実行する（%S と %d は一時ディレクトリに置き換える）。
# アラートの仕組みは 1024 番未満のポートで待ち受けるので、ユニットの AmbientCapabilities と同じ権限を渡す
run_unit() {
  local cmd
  cmd="$(sed -n '/^ExecStart=/,/[^\\]$/p' "/etc/systemd/system/$1" | sed -e 's/^ExecStart=//' -e 's/\\$//' | tr '\n' ' ')"
  cmd="${cmd//%S/\/tmp\/mon\/state}"
  cmd="${cmd//%d/\/tmp\/mon\/cred}"
  cmd="${cmd//\/etc\/agent-env\/monitoring\/scrape.yml/\/tmp\/mon\/scrape.yml}"
  cmd="${cmd//\/etc\/agent-env\/monitoring\/alertmanager.yml/\/tmp\/mon\/alertmanager.yml}"
  cmd="${cmd//\/etc\/agent-env\/monitoring\/alerts-logs.yml/\/tmp\/mon\/alerts-logs.yml}"
  # アラートの条件は、1 分ごとではなく 2 秒ごとに調べる
  cmd="${cmd//-evaluationInterval=1m/-evaluationInterval=2s}"
  # VictoriaMetrics は、収集したデータを 30 秒間は問い合わせの結果に出さない（-search.latencyOffset の既定）。検査では待てないので 0 にする。
  # vmalert も、それに合わせて評価の時刻を遅らせない
  if [[ "$1" == agent-env-victoriametrics*.service ]]; then cmd="${cmd} -search.latencyOffset=0s"; fi
  if [[ "$1" == agent-env-vmalert-metrics.service ]]; then cmd="${cmd} -rule.evalDelay=0s"; fi
  (setpriv --reuid=nobody --regid=nogroup --clear-groups --inh-caps=+net_bind_service --ambient-caps=+net_bind_service \
    bash -c "exec ${cmd}" > "/tmp/mon/$1.log" 2>&1 &)
}

# wait_url <URL>...: どの URL も応答するまで、最大 30 秒ずつ待つ。応答しなければ、サービスのログを表示して失敗する
wait_url() {
  local url
  for url in "$@"; do
    for _ in $(seq 30); do curl -sf -o /dev/null "${url}" && break; sleep 1; done
    curl -sf -o /dev/null "${url}" || { tail -n 20 /tmp/mon/*.log; return 1; }
  done
}

# vm_query <問い合わせ> <含むべき文字列>: VictoriaMetrics への問い合わせの結果に、文字列が含まれること
vm_query() { local r; r="$(curl -s http://127.0.0.1:8428/api/v1/query --data-urlencode "query=$1")"; grep -qF -- "$2" <<< "${r}"; }

# vl_query <問い合わせ> <含むべき文字列>: VictoriaLogs への問い合わせの結果に、文字列が含まれること
vl_query() { local r; r="$(curl -s http://127.0.0.1:9428/select/logsql/query --data-urlencode "query=$1")"; grep -qF -- "$2" <<< "${r}"; }

# scrape_status <ポート>: VictoriaMetrics の取得対象ごとの状態と直近のエラーを表示する（失敗したときの手がかり）
scrape_status() {
  curl -s "http://127.0.0.1:$1/api/v1/targets" | jq -c '.data.activeTargets[] | {job: .labels.job, health, lastError}' >&2 || true
}

# wait_query <vm_query|vl_query> <問い合わせ> <含むべき文字列> [最大の秒数]: 結果に含まれるまで待ち、含まれなければ失敗する
wait_query() {
  local fn="$1" q="$2" want="$3" n="${4:-60}"
  for _ in $(seq "${n}"); do "${fn}" "${q}" "${want}" && return 0; sleep 1; done
  "${fn}" "${q}" "${want}" || { echo "結果に含まれません: ${q} / ${want}" >&2; scrape_status 8428; return 1; }
}

# start_fake_llm: 偽の llama-server（fake-llm.py）を 127.0.0.1:8080 で起動し、応答するまで待つ。止めるときは stop_fake_llm
start_fake_llm() {
  (python3 "$(dirname "${BASH_SOURCE[0]}")/fake-llm.py" & echo $! > /tmp/fake-llm.pid)
  for _ in $(seq 30); do curl -sf -o /dev/null http://127.0.0.1:8080/models && break; sleep 1; done
}
stop_fake_llm() { kill "$(cat /tmp/fake-llm.pid)"; }
