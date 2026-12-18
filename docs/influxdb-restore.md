# InfluxDB backup restore

Select a completed `session-usage/<run-id>/` S3 prefix. The downloader checks
the native manifest and artifact sizes, not checksums or source parity.

The matching restore ConfigMap, backup and checker CronJobs must be deployed.
The operator needs `kubectl`, `jq`, an explicit context and
permissions to read CronJobs and ConfigMaps, create and inspect Jobs, and list
Pods and read their logs.

## Restore

**The command deletes an existing target bucket by default.** Verify the
context, endpoint, prefix and target before running it:

```sh
sh scripts/run-influxdb-restore.sh \
  --context CONTEXT --prefix session-usage/RUN_ID/
```

The namespace is always `core`. CONTEXT is k8s context. 
The command discovers exactly one backup and one checker CronJob by component
label, and one restore ConfigMap with matching chart-generated names. Helm
ownership annotations are not required. Missing, multiple or inconsistent
matches fail before Job creation. The default InfluxDB target is
`session-usage`; `--influx-bucket NAME` selects another target. The S3 bucket
is derived from the deployed backup and checker configuration.
InfluxDB cannot restore into an existing bucket, so either existing target is
deleted and recreated. The command creates a Job whose Pod has an AWS
downloader init container and an InfluxDB restore container sharing a bounded
volume. It runs the helpers from the deployed restore ConfigMap, without
comparing them to the checkout. An alternative name is not a safety boundary:
any existing target, including a test bucket, is replaced. The Job uses
`backoffLimit: 0` and `restartPolicy: Never` to disable automatic restore retries.

## Failure and evidence

The command prints the target endpoint, bucket and Job name, then reports its
Pod name, observed Pod and container states and elapsed seconds roughly every
30 seconds. Completion and failure are determined from the Job conditions.
Inspect the Pod's `download` and `restore` container logs when needed. The Job
and its Pod are automatically deleted 24 hours after the Job finishes, whether
it succeeds or fails (`ttlSecondsAfterFinished: 86400`). Save any logs needed
for diagnosis before then. This TTL does not stop a running or stuck Job.

If failure occurs after `delete_result=success`, the original bucket may be
absent or partially restored. Keep writers paused, retain the S3 backup and
save the Pod logs before automatic cleanup, inspect the target state, and
decide the next recovery action manually.
Do not blindly retry into an existing or partial bucket. The Pod's `emptyDir`
is temporary, not a durable backup.


