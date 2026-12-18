#!/bin/sh
set -eu

: "${BACKUP_BUCKET:?BACKUP_BUCKET is required}"
: "${AWS_REGION:?AWS_REGION is required}"
: "${ENVIRONMENT:?ENVIRONMENT is required}"

prefix=""
timestamp=""
age=""

result() {
  jq -cn --arg environment "$ENVIRONMENT" --arg prefix "$prefix" \
    --arg timestamp "$timestamp" --arg age "$age" \
    --arg result "$1" --arg reason "$2" \
    '{environment: $environment, dataset: "session-usage",
      selected_prefix: (if $prefix == "" then null else $prefix end),
      manifest_timestamp: (if $timestamp == "" then null else $timestamp end),
      age_seconds: (if $age == "" then null else ($age | tonumber) end),
      result: $result, reason: $reason}'
}

fail() {
  result failure "$1"
  exit 1
}

work="$(mktemp -d)"
trap 'rm -f "$work/list" "$work/manifest"; rmdir "$work"' EXIT

best=null
token=""
while :; do
  if [ -n "$token" ]; then
    set -- --continuation-token "$token"
  else
    set --
  fi
  if ! aws s3api list-objects-v2 --bucket "$BACKUP_BUCKET" \
    --prefix session-usage/ --max-keys 1000 --no-paginate "$@" \
    --output json --no-cli-pager >"$work/list" 2>/dev/null; then
    fail "s3_listing_unconfirmed"
  fi
  if ! page="$(jq -ce --argjson best "$best" '
    def epoch:
      . as $stamp |
      (sub("\\.[0-9]+(?=Z|\\+00:00$)"; "") |
       sub("\\+00:00$"; "Z") | fromdateiso8601) +
      ([$stamp | capture("\\.(?<digits>[0-9]+)(Z|\\+00:00)$").digits][0] // "0" |
       ("0." + .) | tonumber);
    if (.IsTruncated | type) != "boolean" or
       (has("Contents") and (.Contents | type) != "array") or
       (.IsTruncated and ((.NextContinuationToken | type) != "string" or
                           .NextContinuationToken == ""))
    then error("invalid listing") else . end |
    {
      best: (([$best] + [(.Contents // [])[] |
        if (.Key | type) != "string" then error("invalid key") else . end |
        select(.Key | test("^session-usage/[^/]+/[^/]+\\.manifest$")) |
        {key: .Key, timestamp: .LastModified, epoch: (.LastModified | epoch)}
      ]) | map(select(. != null)) | max_by(.epoch, .key)),
      next: (if .IsTruncated then .NextContinuationToken else "" end)
    }
  ' "$work/list" 2>/dev/null)"; then
    fail "s3_listing_unconfirmed"
  fi
  best="$(printf '%s' "$page" | jq -c '.best')"
  next="$(printf '%s' "$page" | jq -r '.next')"
  [ -n "$next" ] || break
  [ "$next" != "$token" ] || fail "s3_listing_unconfirmed"
  token="$next"
done

if [ "$best" = null ]; then
  fail "no_completion_manifest"
fi
key="$(printf '%s' "$best" | jq -r '.key')"
timestamp="$(printf '%s' "$best" | jq -r '.timestamp')"
epoch="$(printf '%s' "$best" | jq -r '.epoch')"
prefix="${key%/*}/"
if ! now="$(date -u +%s.%N)" || ! age="$(jq -nr \
  --arg now "$now" --arg epoch "$epoch" '($now | tonumber) - ($epoch | tonumber)' 2>/dev/null)"; then
  fail "clock_unconfirmed"
fi
if ! jq -en --argjson age "$age" '$age >= 0' >/dev/null; then
  fail "invalid_manifest_timestamp"
fi
if ! aws s3api get-object --bucket "$BACKUP_BUCKET" --key "$key" \
  --no-cli-pager "$work/manifest" > /dev/null 2>&1; then
  fail "manifest_access_unconfirmed"
fi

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
' "$work/manifest" >/dev/null 2>&1; then
  fail "invalid_manifest"
fi
if jq -en --argjson age "$age" '$age > 115200' >/dev/null; then
  fail "stale_manifest"
fi
result success "fresh_manifest"
