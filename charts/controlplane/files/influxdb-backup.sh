#!/bin/sh
set -eu

: "${BACKUP_DIR:=/backup}"
: "${INFLUX_HOST:?INFLUX_HOST is required}"
: "${INFLUX_ORG:?INFLUX_ORG is required}"
: "${INFLUX_TOKEN:?INFLUX_TOKEN is required}"

if [ -e "$BACKUP_DIR" ]; then
  printf 'backup directory must not exist before InfluxDB backup: %s\n' "$BACKUP_DIR" >&2
  exit 1
fi

mkdir -p "$(dirname "$BACKUP_DIR")"
export INFLUX_HOST INFLUX_ORG INFLUX_TOKEN
influx backup "$BACKUP_DIR" --bucket session-usage
