#!/bin/bash
# Run this before `docker compose down` (or any full-stack rebuild that
# recreates the `localstack` container) if you want to keep your uploaded
# videos/renditions across the restart.
#
# Why this exists: LocalStack's S3 provider has no real persistence in the
# unlicensed Community edition — PERSISTENCE=1 doesn't cover it (confirmed
# against LocalStack's own docs: the Persistence feature is listed under
# "Included in Plans: Base, Ultimate", both paid; `/_localstack/info` on
# this image reports `"edition": "community", "is_license_activated":
# false`). DynamoDB survives restarts because its backend happens to write
# an on-disk store regardless of edition — S3 objects live in memory only
# and vanish on every container recreation. This script is the standard
# community workaround (sync to a host-mounted directory manually; see
# localstack-init/init-aws.sh for the matching restore-on-startup half).
set -euo pipefail
cd "$(dirname "$0")/.."

docker compose exec -T localstack awslocal s3 sync s3://upload-service-media /s3-backup
count=$(find s3-backup -type f 2>/dev/null | wc -l)
echo "Backed up ${count} object(s) to vod-infra/s3-backup/ — restored automatically on the next docker compose up."
