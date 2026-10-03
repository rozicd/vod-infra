#!/bin/bash
# Runs automatically once LocalStack is ready (mounted at /etc/localstack/init/ready.d).
# Creates the S3 bucket, DynamoDB tables, and SNS/SQS fan-out the app
# services expect, so their /health/ready checks pass without any manual
# setup.
#
# PERSISTENCE=1 means this script runs again on every restart against a
# backing store that may already have everything in it from last time (see
# docker-compose.yml's localstack-data volume) — LocalStack re-runs ready.d
# scripts unconditionally, it doesn't skip them just because the resources
# already exist. So every creation call below must tolerate "already
# exists" rather than erroring, or `set -euo pipefail` aborts the whole
# script partway through on the second run. S3/DynamoDB creation calls
# aren't idempotent on their own (they error loudly), so those two are
# explicitly guarded; the SNS/SQS calls in subscribe_queue_to_topic already
# are idempotent as written (create-queue with no attributes, then a
# separate set-queue-attributes; create-topic/subscribe are idempotent by
# name in AWS's own API design) — no guard needed there.
set -euo pipefail

if ! awslocal s3api head-bucket --bucket upload-service-media >/dev/null 2>&1; then
  awslocal s3 mb s3://upload-service-media
fi

# S3 itself has no real persistence in this (unlicensed, Community-edition)
# LocalStack image — see docker-compose.yml's `s3-backup` mount comment for
# why. This restores whatever was last backed up there via
# `scripts/backup-s3.sh`, so a `docker compose down`/`up` cycle only loses
# what changed *since* your last backup, not everything. `sync` is
# idempotent (only copies what's missing/changed) and a no-op on a fresh
# checkout with nothing backed up yet.
#
# Excludes dotfiles from the "is there anything to restore" check —
# `s3-backup/.gitkeep` (kept so git tracks the otherwise-empty directory)
# would otherwise always count as "something backed up" and get uploaded
# as a stray S3 object named ".gitkeep" on every single startup.
if [ -n "$(find /s3-backup -mindepth 1 -not -name '.*' -print -quit 2>/dev/null)" ]; then
  echo "Restoring S3 objects from /s3-backup..."
  awslocal s3 sync /s3-backup s3://upload-service-media
fi

create_table_if_not_exists() {
  local table_name="$1"
  if awslocal dynamodb describe-table --table-name "$table_name" >/dev/null 2>&1; then
    return 0
  fi
  # Partition key must be "upload_id" for both tables — that's the attribute
  # name services/uploads.py and services/catalog.py actually read/write
  # (table.get_item(Key={"upload_id": ...})). This was previously declared
  # as "id" here, which would fail every real put_item/get_item call with a
  # ValidationException.
  awslocal dynamodb create-table \
    --table-name "$table_name" \
    --attribute-definitions AttributeName=upload_id,AttributeType=S \
    --key-schema AttributeName=upload_id,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST
}

create_table_if_not_exists upload-service-uploads
create_table_if_not_exists catalog-service-entries
create_table_if_not_exists notification-service-notifications

# --- SNS fan-out: one topic, N per-consumer SQS queues ------------------
#
# Two independent consumers can't share one SQS queue — SQS's
# competing-consumer semantics would split delivery between them instead of
# each getting every message — so every one-event-many-consumers edge in
# this system (upload-service -> {catalog-service, transcoding-service},
# transcoding-service -> {catalog-service, notification-service}) publishes
# to an SNS topic instead, with each consumer subscribing its own queue.
#
# subscribe_queue_to_topic builds one such subscription: a queue + its own
# DLQ (redrive after max_receive_count failed attempts), an access policy
# letting the topic deliver to the queue, and a raw-delivery subscription —
# so the queue's message Body is the exact JSON the publisher sent, SNS's
# own envelope stripped, consumers don't need to know SNS is involved at all.
#
# Built with python3 (present in the localstack image) rather than
# hand-escaped shell string concatenation — both RedrivePolicy and the SQS
# access Policy are themselves JSON strings nested inside --attributes JSON,
# which is a nuisance to get right by hand.
subscribe_queue_to_topic() {
  local topic_arn="$1"
  local queue_name="$2"
  local max_receive_count="$3"
  local visibility_timeout="$4"

  local dlq_url dlq_arn queue_url queue_arn queue_attrs

  dlq_url=$(awslocal sqs create-queue --queue-name "${queue_name}-dlq" --query 'QueueUrl' --output text)
  dlq_arn=$(awslocal sqs get-queue-attributes --queue-url "$dlq_url" \
    --attribute-names QueueArn --query 'Attributes.QueueArn' --output text)

  queue_url=$(awslocal sqs create-queue --queue-name "$queue_name" --query 'QueueUrl' --output text)
  queue_arn=$(awslocal sqs get-queue-attributes --queue-url "$queue_url" \
    --attribute-names QueueArn --query 'Attributes.QueueArn' --output text)

  queue_attrs=$(python3 -c "
import json, sys
dlq_arn, queue_arn, topic_arn, max_receive_count, visibility_timeout = sys.argv[1:6]
redrive_policy = json.dumps({'deadLetterTargetArn': dlq_arn, 'maxReceiveCount': max_receive_count})
access_policy = json.dumps({
    'Version': '2012-10-17',
    'Statement': [{
        'Effect': 'Allow',
        'Principal': {'Service': 'sns.amazonaws.com'},
        'Action': 'sqs:SendMessage',
        'Resource': queue_arn,
        'Condition': {'ArnEquals': {'aws:SourceArn': topic_arn}},
    }],
})
print(json.dumps({
    'RedrivePolicy': redrive_policy,
    'Policy': access_policy,
    'VisibilityTimeout': visibility_timeout,
}))
" "$dlq_arn" "$queue_arn" "$topic_arn" "$max_receive_count" "$visibility_timeout")

  awslocal sqs set-queue-attributes --queue-url "$queue_url" --attributes "$queue_attrs"

  awslocal sns subscribe \
    --topic-arn "$topic_arn" \
    --protocol sqs \
    --notification-endpoint "$queue_arn" \
    --attributes RawMessageDelivery=true
}

# upload-service publishes one upload.created event per upload here.
UPLOAD_EVENTS_TOPIC_ARN=$(awslocal sns create-topic --name upload-events --query 'TopicArn' --output text)

# catalog-service's consumer queue — name/redrive policy unchanged from
# before the SNS fan-out existed (it was previously the direct target of
# upload-service's send_message call), so catalog-service's own code and
# config don't need to change.
subscribe_queue_to_topic "$UPLOAD_EVENTS_TOPIC_ARN" upload-events 5 30

# transcoding-service's consumer queue. Lower maxReceiveCount (3, vs. 5 for
# upload-events) because a retry here means redoing real FFmpeg work, not a
# cheap DynamoDB write — a poison message should land on the DLQ sooner.
# VisibilityTimeout is generous (900s) because a transcode job can run for
# minutes. No visibility-timeout heartbeat exists yet for jobs that run
# longer than this — known gap, deliberately deferred, see
# vod-transcoding-service/HANDOFF.md → "Open items".
subscribe_queue_to_topic "$UPLOAD_EVENTS_TOPIC_ARN" transcoding-jobs 3 900

# transcoding-service publishes one transcoding.completed/transcoding.failed
# event per finished (or failed) job here — see
# vod-transcoding-service/services/transcoding.py::_publish_completion_event.
# catalog-service and notification-service both need it (catalog-service to
# flip availability_status, notification-service to tell the user), so it
# gets the same one-topic-two-queues fan-out as upload-events. Both
# consumers are now built (vod-catalog-service/worker_transcoding.py,
# vod-notification-service/worker.py).
TRANSCODING_EVENTS_TOPIC_ARN=$(awslocal sns create-topic --name transcoding-events --query 'TopicArn' --output text)
subscribe_queue_to_topic "$TRANSCODING_EVENTS_TOPIC_ARN" catalog-service-transcoding-events 5 30
subscribe_queue_to_topic "$TRANSCODING_EVENTS_TOPIC_ARN" notification-service-transcoding-events 5 30
