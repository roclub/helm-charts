#!/bin/sh
set -eu

: "${INFLUX_HOST:?INFLUX_HOST is required}"
: "${INFLUX_ORG:?INFLUX_ORG is required}"
: "${INFLUX_TOKEN:?INFLUX_TOKEN is required}"
: "${RESTORE_DIR:?RESTORE_DIR is required}"
TARGET_BUCKET=${TARGET_BUCKET:-session-usage}
case "$INFLUX_HOST" in http://?*|https://?*) ;; *) printf 'invalid InfluxDB host\n' >&2; exit 1 ;; esac
case "$TARGET_BUCKET" in ""|*[!A-Za-z0-9_-]*) printf 'invalid target bucket\n' >&2; exit 1 ;; esac
[ -f "$RESTORE_DIR/.download-complete" ] || {
  printf 'completed download is required\n' >&2; exit 1;
}
export INFLUX_HOST INFLUX_ORG INFLUX_TOKEN
unset HTTP_PROXY HTTPS_PROXY ALL_PROXY http_proxy https_proxy all_proxy
influx ping >/dev/null
buckets=$(influx bucket list --hide-headers)
if printf '%s\n' "$buckets" | awk -F '\t' -v name="$TARGET_BUCKET" '$2 == name { found=1 } END { exit !found }'; then
  influx bucket delete --name "$TARGET_BUCKET"
  printf 'delete_result=success\n'
fi
restore_start=$(date -u +%s)
if [ "$TARGET_BUCKET" = session-usage ]; then
  influx restore --bucket session-usage "$RESTORE_DIR"
else
  influx restore --bucket session-usage --new-bucket "$TARGET_BUCKET" "$RESTORE_DIR"
fi
restore_end=$(date -u +%s)
printf 'native_restore_seconds=%s\n' "$((restore_end - restore_start))"
printf 'restore_result=success\n'
