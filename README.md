# infra

Docker Compose stack for local development and Terraform configuration for AWS deployment.

## Local dev

```
docker compose up --build
```

Currently wired: `upload-service` (http://localhost:8000),
`catalog-service` (http://localhost:8001) + its two workers
(`catalog-service-worker`, `catalog-service-transcoding-worker`),
`transcoding-service` (http://localhost:8002) + `transcoding-service-worker`,
`delivery-service` (http://localhost:8003), `notification-service`
(http://localhost:8004) + `notification-service-worker`, `frontend`
(http://localhost:4200 — the actual UI to look at, now including an upload
dialog and a notifications panel), `localstack` (S3 + DynamoDB + SQS + SNS,
http://localhost:4566), `jaeger` (traces UI at http://localhost:16686), and
the observability stack: `prometheus` (http://localhost:9090),
`loki` (http://localhost:3100) + `alloy` (log shipping,
http://localhost:12345), and `grafana` (http://localhost:3000, anonymous
Admin — all three datasources auto-provisioned). See
`obsidian-vault/architecture/observability-stack.md` for what's built vs.
still open (dashboards, alerting). `localstack-init/init-aws.sh` provisions
the S3 bucket, all three DynamoDB tables, and the full SNS fan-out
(`upload-events` and `transcoding-events` topics, one SQS queue+DLQ per
consumer) on startup.

## Data persistence across restarts

`localstack` runs with `PERSISTENCE=1` and a bind-mounted state directory
(`./localstack-data:/var/lib/localstack`), so **DynamoDB** entries survive
`docker compose down`/`up` — its backend writes a real on-disk store
regardless of LocalStack edition. `localstack-data/` is gitignored; delete
that directory (with the stack stopped) to force a genuinely clean slate.

**S3 does not survive a restart this way — this was tried and confirmed
broken.** LocalStack's S3 "Persistence" snapshot feature is a paid-plan-only
feature (its own docs list it under "Included in Plans: Base, Ultimate";
`curl http://localhost:4566/_localstack/info` on this image reports
`"edition": "community", "is_license_activated": false`) — `PERSISTENCE=1`
simply doesn't apply to S3 here, `docker compose down`/`up` (or any
container recreation of `localstack`, including a full `--build`) wipes
every uploaded video and rendition. The manual workaround: run
`./scripts/backup-s3.sh` *before* tearing the stack down — it syncs the
bucket into the bind-mounted `s3-backup/` directory, which
`localstack-init/init-aws.sh` syncs back into the bucket automatically on
the next `docker compose up`. Skipping that step means starting from an
empty bucket (DynamoDB entries will still reference S3 keys that no longer
exist — same symptom as the "video listed but empty player" issue this was
found from).

This has one consequence for `localstack-init/init-aws.sh`: LocalStack
re-runs `ready.d` scripts on **every** startup regardless of whether the
resources already exist from a previous run, so every creation call in that
script has to tolerate "already exists" rather than erroring under
`set -euo pipefail` — see the script's own comments before changing it
further; don't reintroduce a bare, non-idempotent `create-*` call there.

## Troubleshooting: bind-mounted files silently not working (Fedora/SELinux)

If a bind-mounted host directory shows up empty or gives "Permission denied"
*inside* the container even though host-side `ls -la` looks fine (e.g.
LocalStack never runs `localstack-init/init-aws.sh`, so buckets/tables/queues
never get created and every service's `/health/ready` stays 503) — this is
SELinux, not a real Unix permissions bug. Fedora/RHEL enforce SELinux by
default, and a bind mount needs an explicit relabel suffix or the container's
process can't read it, regardless of `rwxr-xr-x`. Every bind mount in this
compose file must have `:z` (or `:Z` for a mount used by only one container)
appended, e.g. `./localstack-init:/etc/localstack/init/ready.d:ro,z`. Add the
same suffix to any new bind mount added later (Prometheus/Grafana config,
etc.) — this isn't a one-time fix, it's a standing requirement on this OS.
