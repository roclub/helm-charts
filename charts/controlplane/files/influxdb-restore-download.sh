#!/bin/sh
set -eu

: "${BACKUP_BUCKET:?BACKUP_BUCKET is required}"
: "${BACKUP_PREFIX:?BACKUP_PREFIX is required}"
: "${AWS_REGION:?AWS_REGION is required}"
: "${RESTORE_DIR:?RESTORE_DIR is required}"

case "$BACKUP_PREFIX" in
  session-usage/*/) ;;
  *) printf 'invalid backup prefix\n' >&2; exit 1 ;;
esac
run_id=${BACKUP_PREFIX#session-usage/}
run_id=${run_id%/}
case "$run_id" in
  ""|*[!A-Za-z0-9_-]*) printf 'invalid backup run id\n' >&2; exit 1 ;;
esac

mkdir "$RESTORE_DIR"
manifests="$RESTORE_DIR/.manifest-list"
tokens="$RESTORE_DIR/.continuation-tokens"
page="$RESTORE_DIR/.listing"
: >"$manifests"
: >"$tokens"
token=
while :; do
  if [ -n "$token" ]; then
    aws s3api list-objects-v2 --bucket "$BACKUP_BUCKET" --prefix "$BACKUP_PREFIX" \
      --continuation-token "$token" --no-paginate --no-cli-pager --output json >"$page"
  else
    aws s3api list-objects-v2 --bucket "$BACKUP_BUCKET" --prefix "$BACKUP_PREFIX" \
      --no-paginate --no-cli-pager --output json >"$page"
  fi
  jq -e '(.IsTruncated | type == "boolean") and
    ((.Contents // []) | type == "array") and
    all((.Contents // [])[]; (.Key | type == "string") and
      (.Size | type == "number" and . >= 0 and floor == .)) and
    (if .IsTruncated then (.NextContinuationToken | type == "string" and length > 0
      and (test("[\\r\\n]") | not)) else true end)' "$page" >/dev/null
  jq -r --arg prefix "$BACKUP_PREFIX" '
    (.Contents // [])[] | select(.Key | endswith(".manifest")) |
    select(.Key | startswith($prefix)) | [(.Key | ltrimstr($prefix)), (.Size | tostring)] | @tsv
  ' "$page" >>"$manifests"
  if [ "$(jq -r '.IsTruncated' "$page")" = false ]; then
    break
  fi
  token=$(jq -r '.NextContinuationToken' "$page")
  if grep -F -x -- "$token" "$tokens" >/dev/null; then
    printf 'repeated S3 continuation token\n' >&2
    exit 1
  fi
  printf '%s\n' "$token" >>"$tokens"
done

if [ "$(wc -l <"$manifests" | tr -d '[:space:]')" != 1 ]; then
  printf 'expected exactly one manifest\n' >&2
  exit 1
fi
tab=$(printf '\t')
IFS="$tab" read -r manifest manifest_size <"$manifests"
case "$manifest" in
  ""|*[!A-Za-z0-9._-]*|.*|*/*) printf 'invalid manifest name\n' >&2; exit 1 ;;
esac
aws s3api get-object --bucket "$BACKUP_BUCKET" --key "$BACKUP_PREFIX$manifest" \
  --no-cli-pager "$RESTORE_DIR/$manifest" >/dev/null
actual=$(wc -c <"$RESTORE_DIR/$manifest" | tr -d '[:space:]')
[ "$actual" = "$manifest_size" ] || { printf 'manifest size mismatch\n' >&2; exit 1; }

artifacts="$RESTORE_DIR/.artifacts"
jq -er '
  def validfile:
    (.fileName | type == "string" and test("^[A-Za-z0-9][A-Za-z0-9._-]*$") and
      (endswith(".manifest") | not)) and
    (.size | type == "number" and . >= 0 and . <= 9007199254740991 and floor == .);
  select(.manifestVersion == 2 and (.kv | validfile) and
    (if has("sql") then (.sql | validfile) else true end) and
    (.buckets | type == "array" and length == 1) and
    .buckets[0].bucketName == "session-usage" and
    (.buckets[0].retentionPolicies | type == "array") and
    all(.buckets[0].retentionPolicies[];
      (.shardGroups | type == "array") and
      all(.shardGroups[]; (.shards | type == "array") and all(.shards[]; validfile)))) |
  [.kv, (if has("sql") then .sql else empty end),
    (.buckets[].retentionPolicies[].shardGroups[].shards[])] |
  select((map(.fileName) | length) == (map(.fileName) | unique | length)) |
  .[] | [.fileName, (.size | tostring)] | @tsv
' "$RESTORE_DIR/$manifest" >"$artifacts" || {
  printf 'invalid native backup manifest\n' >&2
  exit 1
}

total=$manifest_size
while IFS="$tab" read -r name size; do
  aws s3api get-object --bucket "$BACKUP_BUCKET" --key "$BACKUP_PREFIX$name" \
    --no-cli-pager "$RESTORE_DIR/$name" >/dev/null
  actual=$(wc -c <"$RESTORE_DIR/$name" | tr -d '[:space:]')
  [ "$actual" = "$size" ] || { printf 'artifact size mismatch: %s\n' "$name" >&2; exit 1; }
  total=$((total + size))
done <"$artifacts"

: >"$RESTORE_DIR/.download-complete"
printf 'download_result=success\nmanifest=%s\ndownload_bytes=%s\n' "$manifest" "$total"
