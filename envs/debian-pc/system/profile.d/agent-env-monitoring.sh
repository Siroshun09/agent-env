# shellcheck shell=sh
# bootstrap.sh が /etc/profile.d/ に配置する。
# Codex の指標を、この PC の監視（VictoriaMetrics）が扱いやすい累積方式で送る。Codex は設定ファイルではなく環境変数で指定する。
# Claude Code は管理者用の設定（managed-settings.json）で差分方式にする（短いセッションの最初の送信分を数え落とさないため）
export OTEL_EXPORTER_OTLP_METRICS_TEMPORALITY_PREFERENCE=cumulative
