#!/bin/sh
set -eu
umask 077

usage() {
  printf '%s\n' "Usage: sh scripts/run-influxdb-restore.sh --context CONTEXT --prefix session-usage/RUN/ [--influx-bucket NAME]"
}
context='' prefix='' influx_bucket=session-usage
while [ "$#" -gt 0 ]; do
  case "$1" in
    --help) usage; exit 0 ;;
    --context|--prefix|--influx-bucket)
      [ "$#" -ge 2 ] || { usage >&2; exit 1; }
      case "$1" in
        --context) context=$2 ;; --prefix) prefix=$2 ;; --influx-bucket) influx_bucket=$2 ;;
      esac
      shift 2 ;;
    *) usage >&2; exit 1 ;;
  esac
done
[ -n "$context" ] || { usage >&2; exit 1; }
case "$prefix" in session-usage/*/) ;; *) printf 'invalid backup prefix\n' >&2; exit 1 ;; esac
run_id=${prefix#session-usage/}
run_id=${run_id%/}
case "$run_id" in ""|*[!A-Za-z0-9_-]*) printf 'invalid run id\n' >&2; exit 1 ;; esac
case "$influx_bucket" in ""|*[!A-Za-z0-9_-]*) printf 'invalid target bucket\n' >&2; exit 1 ;; esac
for command in kubectl jq; do
  command -v "$command" >/dev/null || { printf '%s is required\n' "$command" >&2; exit 1; }
done
start=$(date -u +%s)
id="$start-$$"
job="influx-restore-$id"
k() { kubectl --context "$context" --namespace core --request-timeout=10s "$@"; }

# Discover a unique pair of CronJobs and validate their chart-generated names.
jobs=$(k get cronjobs -o json)
config=$(printf '%s' "$jobs" | jq -ce '
  def one: if length == 1 then .[0] else error("expected exactly one matching object") end;
  def base($suffix; $max):
    if type != "string" then error("CronJob name is missing")
    elif (endswith($suffix) | not) then error("unexpected CronJob name suffix")
    else rtrimstr($suffix) |
      if length > 0 and length <= $max then . else error("invalid CronJob name base") end
    end;
  def env($n): [.env[] | select(.name == $n)] | one;
  ([.items[] | select(.metadata.labels["app.kubernetes.io/component"] == "influxdb-backup")] |
    if length == 1 then .[0] else error("expected exactly one backup CronJob") end) as $backupJob |
  ([.items[] | select(.metadata.labels["app.kubernetes.io/component"] == "influxdb-backup-checker")] |
    if length == 1 then .[0] else error("expected exactly one checker CronJob") end) as $checkerJob |
  ($backupJob.metadata.name | base("-influxdb-backup"; 36)) as $backupBase |
  ($checkerJob.metadata.name | base("-influxdb-backup-checker"; 28)) as $checkerBase |
  if ($backupBase | if length < 28 then . else .[0:28] | rtrimstr("-") end) != $checkerBase then
    error("backup and checker CronJob names do not match")
  else . end |
  ($backupJob.spec.jobTemplate.spec) as $backup |
  ($checkerJob.spec.jobTemplate.spec.template.spec) as $checker |
  ([$backup.template.spec.initContainers[] | select(.name == "create-session-usage-backup")] | one) as $influx |
  ([$backup.template.spec.containers[] | select(.name == "upload-session-usage-backup")] | one) as $upload |
  ([$checker.containers[] | select(.name == "checker")] | one) as $reader |
  ([$backup.template.spec.volumes[] | select(.name == "backup-work")] | one | .emptyDir.sizeLimit) as $size |
  {backupBase: $backupBase, serviceAccount: $checker.serviceAccountName,
   size: $size, influxImage: $influx.image, awsImage: $upload.image,
   influxResources: $influx.resources, awsResources: $upload.resources,
   host: ($influx | env("INFLUX_HOST") | .value), org: ($influx | env("INFLUX_ORG") | .value),
   token: ($influx | env("INFLUX_TOKEN") | .valueFrom.secretKeyRef),
   s3Bucket: ($upload | env("BACKUP_BUCKET") | .value), region: ($upload | env("AWS_REGION") | .value),
   readerBucket: ($reader | env("BACKUP_BUCKET") | .value), readerRegion: ($reader | env("AWS_REGION") | .value)} |
  select(([.serviceAccount,.size,.influxImage,.awsImage,.host,.org,.token.name,.token.key,.s3Bucket,.region] | all(type == "string" and length > 0)) and
    (.host | test("^https?://[A-Za-z0-9._-]+(:[0-9]+)?$")) and .s3Bucket == .readerBucket and .region == .readerRegion and
    ([.influxResources,.awsResources] | all(.requests.cpu and .requests.memory and .limits.cpu and .limits.memory)))
') || { printf 'invalid or ambiguous deployed configuration\n' >&2; exit 1; }
maps=$(k get configmaps -o json)
backup_base=$(printf '%s' "$config" | jq -r '.backupBase')
cm=$(printf '%s' "$maps" | jq -er --arg backupBase "$backup_base" '
  [.items[] | .metadata.name? | select(type == "string") |
    select(endswith("-influxdb-restore-scripts")) |
    rtrimstr("-influxdb-restore-scripts") |
    select(length > 0 and length <= 38) |
    select((if length < 36 then . else .[0:36] | rtrimstr("-") end) == $backupBase) |
    . + "-influxdb-restore-scripts"] |
  if length == 1 then .[0] else error("expected exactly one matching restore ConfigMap") end
') || { printf 'missing or ambiguous matching restore ConfigMap\n' >&2; exit 1; }
chart_base=${cm%-influxdb-restore-scripts}
# The deployed ConfigMap is authoritative; copy both helpers into shared work storage.
manifest=$(jq -n --argjson c "$config" --arg name "$job" --arg cm "$cm" --arg prefix "$prefix" \
  --arg influx_bucket "$influx_bucket" '
  def value($name;$value): {name:$name,value:$value};
  {apiVersion:"batch/v1",kind:"Job",metadata:{name:$name},spec:{
    backoffLimit:0,ttlSecondsAfterFinished:86400,template:{spec:{
    serviceAccountName:$c.serviceAccount,automountServiceAccountToken:false,restartPolicy:"Never",
    initContainers:[
      {name:"download",image:$c.awsImage,resources:$c.awsResources,command:["/bin/sh","-c",
        "set -eu; cp /scripts/influxdb-restore-download.sh /work/download-helper; cp /scripts/influxdb-restore.sh /work/restore-helper; /bin/sh /work/download-helper"],
       env:[value("BACKUP_BUCKET";$c.s3Bucket),value("BACKUP_PREFIX";$prefix),value("AWS_REGION";$c.region),
            value("RESTORE_DIR";"/work/backup"),value("AWS_EC2_METADATA_DISABLED";"true")],
       volumeMounts:[{name:"scripts",mountPath:"/scripts",readOnly:true},{name:"work",mountPath:"/work"}]}
    ],containers:[
      {name:"restore",image:$c.influxImage,resources:$c.influxResources,command:["/bin/sh","-c",
        "set -eu; /bin/sh /work/restore-helper"],
       env:[value("INFLUX_HOST";$c.host),value("INFLUX_ORG";$c.org),{name:"INFLUX_TOKEN",valueFrom:{secretKeyRef:$c.token}},
            value("TARGET_BUCKET";$influx_bucket),
            value("RESTORE_DIR";"/work/backup")],
       volumeMounts:[{name:"work",mountPath:"/work"}]}
    ],volumes:[{name:"scripts",configMap:{name:$cm,defaultMode:365}},{name:"work",emptyDir:{sizeLimit:$c.size}}]
  }}}}')
printf 'target=%s influx_bucket=%s chart_base=%s job=%s; existing bucket will be deleted; job and pod expire 24h after completion or failure\n' \
  "$(printf '%s' "$config" | jq -r '.host')" "$influx_bucket" "$chart_base" "$job" >&2
if ! printf '%s' "$manifest" | k create -f -; then
  printf 'job creation result may be unknown; inspect job %s and target before retrying\n' "$job" >&2
  exit 1
fi
last_report=$((start - 30))
# Report only observed states and elapsed wall time; waiting has no overall deadline.
while :; do
  job_state=$(k get job "$job" -o json) || {
    printf 'cannot observe job %s; inspect job and target before retrying\n' "$job" >&2; exit 1;
  }
  pods=$(k get pods -l "batch.kubernetes.io/job-name=$job" -o json) || {
    printf 'cannot observe pods for job %s; inspect job and target before retrying\n' "$job" >&2; exit 1;
  }
  pod=$(printf '%s' "$pods" | jq -r '.items[0].metadata.name // empty')
  job_status=$(printf '%s' "$job_state" | jq -r '[.status.conditions[]? |
    select(.status == "True" and (.type == "Complete" or .type == "Failed")) | .type] |
    first // "Running"')
  case "$job_status" in
    Complete)
      if [ -n "$pod" ]; then k logs "$pod" -c restore || :; fi
      exit 0 ;;
    Failed)
      if [ -n "$pod" ]; then
        k logs "$pod" -c download >&2 || :
        k logs "$pod" -c restore >&2 || :
      fi
      printf 'restore failed; inspect job %s and pod %s before automatic cleanup in 24h\n' "$job" "${pod:-not-created}" >&2
      exit 1 ;;
  esac
  now=$(date -u +%s)
  if [ $((now - last_report)) -ge 30 ]; then
    status=$(printf '%s' "$pods" | jq -r '.items[0].status.phase // "Pending"')
    stage=$(printf '%s' "$pods" | jq -r '.items[0] |
      [.status.initContainerStatuses[]?, .status.containerStatuses[]?] |
      map(.name + ":" + ((.state // {}) | keys | first // "unknown")) | join(",")')
    printf 'time=%s job=%s pod=%s phase=%s stage=%s elapsed_seconds=%s\n' \
      "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$job" "${pod:-not-created}" "$status" "${stage:-unknown}" "$((now - start))" >&2
    last_report=$now
  fi
  sleep 2
done
