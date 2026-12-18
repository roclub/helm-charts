#!/bin/sh
set -eu

: "${BACKUP_BUCKET:?BACKUP_BUCKET is required}"
: "${AWS_REGION:?AWS_REGION is required}"
: "${BACKUP_RUN_ID_FILE:=/work/run-id}"

if [ "${1:-}" = preflight ]; then
  BACKUP_RUN_ID="$(date -u '+%Y%m%dT%H%M%SZ')"
  : "${BACKUP_RUN_ID:?date returned an empty backup run ID}"

  run_prefix="session-usage/$BACKUP_RUN_ID/"
  if ! object_count="$(aws s3api list-objects-v2 \
    --bucket "$BACKUP_BUCKET" \
    --prefix "$run_prefix" \
    --max-keys 1 \
    --query KeyCount \
    --output text \
    --no-cli-pager)"; then
    printf 'could not check S3 backup prefix: %s\n' "$run_prefix" >&2
    exit 1
  fi
  if [ "$object_count" != 0 ]; then
    printf 'refusing to reuse non-empty S3 backup prefix: %s\n' "$run_prefix" >&2
    exit 1
  fi
  printf '%s\n' "$BACKUP_RUN_ID" >"$BACKUP_RUN_ID_FILE"
  printf 'selected S3 backup prefix: %s\n' "$run_prefix"
  exit 0
fi

BACKUP_RUN_ID="$(cat "$BACKUP_RUN_ID_FILE")"
: "${BACKUP_RUN_ID:?backup run ID file is empty}"
: "${BACKUP_DIR:?BACKUP_DIR is required}"

artifact_list="$(mktemp)"
upload_id=""
upload_key=""
part_file=""
part_list=""
parts_json=""

cleanup() {
  result=$?
  trap - EXIT

  if [ -n "$upload_id" ]; then
    if ! aws s3api abort-multipart-upload \
      --bucket "$BACKUP_BUCKET" --key "$upload_key" --upload-id "$upload_id" \
      --no-cli-pager >/dev/null; then
      printf 'failed to abort multipart upload for %s\n' "$upload_key" >&2
      result=1
    fi
  fi
  rm -f "$artifact_list" ${part_file:+"$part_file"} ${part_list:+"$part_list"} ${parts_json:+"$parts_json"}
  exit "$result"
}
trap cleanup EXIT

manifest_path=""
manifest_count=0
for candidate in "$BACKUP_DIR"/*.manifest; do
  if [ -f "$candidate" ]; then
    manifest_count=$((manifest_count + 1))
    manifest_path="$candidate"
  fi
done
if [ "$manifest_count" -ne 1 ]; then
  printf 'expected exactly one native InfluxDB manifest; found %s\n' "$manifest_count" >&2
  exit 1
fi

manifest_name="${manifest_path##*/}"
if ! jq -e --arg bucket "session-usage" '
  .manifestVersion == 2 and
  (.kv.fileName | type == "string") and
  (.kv.size | type == "number" and . >= 0 and floor == .) and
  ((has("sql") | not) or
    ((.sql.fileName | type == "string") and
     (.sql.size | type == "number" and . >= 0 and floor == .))) and
  (.buckets | type == "array" and length == 1) and
  (.buckets[0].bucketName == $bucket) and
  (.buckets[0].retentionPolicies | type == "array") and
  all(.buckets[0].retentionPolicies[];
    (.shardGroups | type == "array") and
    all(.shardGroups[];
      (.shards | type == "array") and
      all(.shards[];
        (.fileName | type == "string") and
        (.size | type == "number" and . >= 0 and floor == .)
      )
    )
  )
' "$manifest_path" >/dev/null; then
  printf 'native InfluxDB manifest is invalid or does not describe only session-usage\n' >&2
  exit 1
fi

if ! jq -er '
  [
    {fileName: .kv.fileName, size: .kv.size},
    (if has("sql") then {fileName: .sql.fileName, size: .sql.size} else empty end),
    (.buckets[] | .retentionPolicies[]? | .shardGroups[]? | .shards[]? |
      {fileName: .fileName, size: .size})
  ]
  | .[]
  | [.fileName, (.size | tostring)]
  | @tsv
' "$manifest_path" >"$artifact_list"; then
  printf 'could not read artifact list from native InfluxDB manifest\n' >&2
  exit 1
fi

validate_artifacts() {
  while IFS="$(printf '\t')" read -r file_name expected_size; do
    case "$file_name" in
      *.manifest)
        printf 'native manifest cannot be uploaded as an artifact\n' >&2
        return 1
        ;;
      ""|.|..|*/*|*'	'*)
        printf 'invalid artifact filename in native manifest: %s\n' "$file_name" >&2
        return 1
        ;;
    esac
    case "$expected_size" in
      ""|*[!0-9]*)
        printf 'invalid artifact size in native manifest for %s\n' "$file_name" >&2
        return 1
        ;;
    esac

    artifact_path="$BACKUP_DIR/$file_name"
    if [ ! -f "$artifact_path" ]; then
      printf 'native manifest artifact is missing: %s\n' "$file_name" >&2
      return 1
    fi
    actual_size="$(wc -c <"$artifact_path" | tr -d '[:space:]')"
    if [ "$actual_size" != "$expected_size" ]; then
      printf 'native manifest size mismatch for %s: expected %s, got %s\n' \
        "$file_name" "$expected_size" "$actual_size" >&2
      return 1
    fi
  done <"$artifact_list"
}

verify_object_size() {
  object_key=$1
  expected_size=$2

  if ! head_result="$(aws s3api head-object \
    --bucket "$BACKUP_BUCKET" \
    --key "$object_key" \
    --no-cli-pager \
    --output json)"; then
    printf 'S3 object verification failed for %s\n' "$object_key" >&2
    return 1
  fi
  if ! remote_size="$(printf '%s' "$head_result" | jq -er '.ContentLength')"; then
    printf 'S3 HEAD response has no object size for %s\n' "$object_key" >&2
    return 1
  fi
  if [ "$remote_size" != "$expected_size" ]; then
    printf 'S3 object size mismatch for %s: expected %s, got %s\n' \
      "$object_key" "$expected_size" "$remote_size" >&2
    return 1
  fi
}

upload_large_artifact() {
  upload_key=$1
  artifact_path=$2
  artifact_size=$3

  part_mib=$(((artifact_size + 10485759999) / 10485760000))
  if [ "$part_mib" -lt 1024 ]; then
    part_mib=1024
  fi
  if [ "$part_mib" -gt 5120 ]; then
    printf 'artifact exceeds the S3 maximum object size: %s\n' "$upload_key" >&2
    return 1
  fi
  response="$(aws s3api create-multipart-upload \
    --bucket "$BACKUP_BUCKET" --key "$upload_key" --no-cli-pager --output json)"
  upload_id="$(printf '%s' "$response" | jq -er '.UploadId | select(type == "string" and length > 0)')"
  part_file="$(mktemp "$BACKUP_DIR/.upload-part.XXXXXX")"
  part_list="$(mktemp)"
  parts_json="$(mktemp)"
  part_number=1
  offset=0
  while [ "$offset" -lt "$artifact_size" ]; do
    dd if="$artifact_path" of="$part_file" bs=1048576 \
      skip="$((offset / 1048576))" count="$part_mib" 2>/dev/null
    response="$(aws s3api upload-part \
      --bucket "$BACKUP_BUCKET" --key "$upload_key" --upload-id "$upload_id" \
      --part-number "$part_number" --body "$part_file" --no-cli-pager --output json)"
    part_etag="$(printf '%s' "$response" | jq -er '.ETag | select(type == "string" and length > 0)')"
    jq -cn --arg etag "$part_etag" --argjson number "$part_number" \
      '{ETag: $etag, PartNumber: $number}' >>"$part_list"
    part_number=$((part_number + 1))
    offset=$((offset + part_mib * 1048576))
  done
  jq -s '{Parts: .}' "$part_list" >"$parts_json"
  aws s3api complete-multipart-upload \
    --bucket "$BACKUP_BUCKET" --key "$upload_key" --upload-id "$upload_id" \
    --multipart-upload "file://$parts_json" --if-none-match '*' \
    --no-cli-pager --output json >/dev/null
  upload_id=""
  rm -f "$part_file" "$part_list" "$parts_json"
  part_file=""
  part_list=""
  parts_json=""
}

validate_artifacts
run_prefix="session-usage/$BACKUP_RUN_ID/"
while IFS="$(printf '\t')" read -r file_name expected_size; do
  artifact_path="$BACKUP_DIR/$file_name"
  object_key="$run_prefix$file_name"
  if [ "$expected_size" -gt 5000000000 ]; then
    upload_large_artifact "$object_key" "$artifact_path" "$expected_size"
  elif ! aws s3api put-object \
    --bucket "$BACKUP_BUCKET" \
    --key "$object_key" \
    --body "$artifact_path" \
    --if-none-match '*' \
    --no-cli-pager \
    --output json \
    >/dev/null; then
    printf 'S3 upload failed for %s\n' "$object_key" >&2
    exit 1
  fi
  verify_object_size "$object_key" "$expected_size"
done <"$artifact_list"

manifest_size="$(wc -c <"$manifest_path" | tr -d '[:space:]')"
manifest_key="$run_prefix$manifest_name"
if ! aws s3api put-object \
  --bucket "$BACKUP_BUCKET" \
  --key "$manifest_key" \
  --body "$manifest_path" \
  --if-none-match '*' \
  --no-cli-pager \
  --output json \
  >/dev/null; then
  printf 'S3 manifest publication failed for %s\n' "$manifest_key" >&2
  exit 1
fi
verify_object_size "$manifest_key" "$manifest_size"

printf 'verified session-usage backup manifest: s3://%s/%s\n' \
  "$BACKUP_BUCKET" "$manifest_key"
