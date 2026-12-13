#!/usr/bin/env bash
#
# Smoke test for an aws-emulator image.
#
# Starts the image in the background, waits until it's healthy, checks that the
# AWS CLI reaches the emulator (not real AWS), then runs a short check for each
# service in SERVICES: S3, DynamoDB, SQS, SNS, KMS, Secrets Manager and SSM.
# Always stops the container at the end, even when a check fails.
#
# Usage:   [SERVICES="..."] [SDK_TESTS="python node java"] tests/smoke-test.sh [image]
# Example: tests/smoke-test.sh aws-emulator-local
#          SERVICES="s3 dynamodb" tests/smoke-test.sh aws-emulator-local
#          SDK_TESTS="python node java" tests/smoke-test.sh aws-emulator-local
#
# Exit code: 0 if every check passed, non-zero otherwise.

# Stop at the first failing command (-e), treat unset variables as errors (-u),
# and make a pipeline fail if any command in it fails (pipefail).
set -euo pipefail

IMAGE="${1:-aws-emulator-local}"
PORT="${PORT:-9297}"
CONTAINER="aws-emulator-smoke-$$"   # $$ is this script's process ID, so names never clash

# A private scratch folder, so the test never touches the real ~/.aws/emulator.
WORKDIR="$(mktemp -d)"
EMU_DIR="$WORKDIR/.aws/emulator/$PORT"
mkdir -p "$WORKDIR/.aws/emulator"

# On Linux (like GitHub Actions), the container must run as correct user ID so it can
# write to the mounted folder. On macOS, Docker Desktop handles this, so keep UID 1000.
if [ "$(uname -s)" = "Linux" ]; then
  RUN_AS="$(id -u):$(id -g)"
else
  RUN_AS="1000:1000"
fi

log()  { echo "==> $*"; }
fail() { echo "FAIL: $*" >&2; exit 1; }

# Runs when the script exits for any reason: success, a failed check, or Ctrl+C.
cleanup() {
  local status=$?
  # Only print logs if the container was actually created.
  if [ "$status" -ne 0 ] && docker container inspect "$CONTAINER" >/dev/null 2>&1; then
    echo "---- emulator logs ----" >&2
    docker logs "$CONTAINER" >&2 2>&1 || true
    echo "-----------------------" >&2
  fi
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
  rm -rf "$WORKDIR"
  # Always end with one clear verdict line.
  if [ "$status" -eq 0 ]; then
    echo "PASS: all smoke tests passed"
  else
    echo "FAIL: smoke test failed (exit code $status)" >&2
  fi
  exit "$status"
}
trap cleanup EXIT

log "Image: $IMAGE"
docker run --rm "$IMAGE" -v

log "Starting the emulator on 127.0.0.1:$PORT"
# No --rm here on purpose: if the emulator crashes, its logs survive for cleanup() to print.
docker run -d --name "$CONTAINER" \
  --user "$RUN_AS" \
  --memory=2g --memory-swap=2g \
  -p "127.0.0.1:${PORT}:${PORT}" \
  -e HOME="$WORKDIR" \
  -v "$WORKDIR/.aws/emulator:$WORKDIR/.aws/emulator" \
  "$IMAGE" -p "$PORT" --telemetry off >/dev/null

log "Waiting for the health check (up to 30 seconds)"
for i in $(seq 30); do
  if curl -sf --cacert "$EMU_DIR/ca.pem" "https://127.0.0.1:${PORT}/__admin/health" >/dev/null 2>&1; then
    log "Healthy after ${i}s"
    break
  fi
  if [ "$i" -eq 30 ]; then
    fail "the emulator wasn't healthy after 30 seconds"
  fi
  sleep 1
done

# Point the AWS CLI at the emulator. These exports only affect this script.
export AWS_ENDPOINT_URL="https://127.0.0.1:${PORT}"
export AWS_SHARED_CREDENTIALS_FILE="$EMU_DIR/emulator_credentials"
export AWS_CONFIG_FILE="$EMU_DIR/config"
export AWS_CA_BUNDLE="$EMU_DIR/ca.pem"
export AWS_EC2_METADATA_DISABLED=true
export AWS_DISABLE_HOST_PREFIX_INJECTION=true
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION=us-east-1
export AWS_PAGER=""   # stop the AWS CLI from opening a pager, which would hang a script
unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE

log "Safety check: are we talking to the emulator?"
ACCOUNT="$(aws sts get-caller-identity --query Account --output text)"
[ "$ACCOUNT" = "000000000000" ] || fail "expected account 000000000000, got '$ACCOUNT'. Requests may be going to real AWS."


# Each service has its own check function below. SERVICES picks which ones run, so a
# service that an emulator version doesn't support yet can be left out without editing
# this file, for example:  SERVICES="s3 dynamodb" tests/smoke-test.sh aws-emulator-local
# Each check uses a few core operations only: enough to prove the service answers,
# not a full test of the service.

# --- S3: bucket, upload, download, list, delete -------------------------------
check_s3() {
  local bucket="smoke-test-bucket-$$"
  aws s3api create-bucket --bucket "$bucket" >/dev/null

  local expected="hello from smoke test $$"
  printf '%s' "$expected" > "$WORKDIR/hello.txt"
  aws s3 cp "$WORKDIR/hello.txt" "s3://$bucket/hello.txt" >/dev/null
  local actual
  actual="$(aws s3 cp "s3://$bucket/hello.txt" -)"
  [ "$actual" = "$expected" ] || fail "S3: downloaded '$actual', expected '$expected'"

  local keys
  keys="$(aws s3api list-objects-v2 --bucket "$bucket" --query 'Contents[].Key' --output text)"
  [ "$keys" = "hello.txt" ] || fail "S3: listed '$keys', expected 'hello.txt'"

  aws s3 rm "s3://$bucket/hello.txt" >/dev/null
  aws s3api delete-bucket --bucket "$bucket"
}

# --- DynamoDB: table, put, get, query ---------------------------------------
check_dynamodb() {
  local table="smoke-test-table-$$"
  aws dynamodb create-table --table-name "$table" \
    --attribute-definitions AttributeName=pk,AttributeType=S \
    --key-schema AttributeName=pk,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST >/dev/null
  aws dynamodb wait table-exists --table-name "$table"

  aws dynamodb put-item --table-name "$table" \
    --item '{"pk": {"S": "item-1"}, "message": {"S": "hello dynamodb"}}'
  local message
  message="$(aws dynamodb get-item --table-name "$table" \
    --key '{"pk": {"S": "item-1"}}' --query 'Item.message.S' --output text)"
  [ "$message" = "hello dynamodb" ] || fail "DynamoDB: got '$message', expected 'hello dynamodb'"

  local count
  count="$(aws dynamodb query --table-name "$table" \
    --key-condition-expression 'pk = :pk' \
    --expression-attribute-values '{":pk": {"S": "item-1"}}' \
    --query 'Count' --output text)"
  [ "$count" = "1" ] || fail "DynamoDB: query returned $count items, expected 1"

  aws dynamodb delete-table --table-name "$table" >/dev/null
}

# --- SQS: queue, send, receive, delete --------------------------------------
check_sqs() {
  local url
  url="$(aws sqs create-queue --queue-name "smoke-test-queue-$$" --query QueueUrl --output text)"

  aws sqs send-message --queue-url "$url" --message-body "hello sqs" >/dev/null
  local received
  received="$(aws sqs receive-message --queue-url "$url" --wait-time-seconds 5 \
    --query 'Messages[0].[Body,ReceiptHandle]' --output text)"
  local body="${received%%$'\t'*}" handle="${received#*$'\t'}"
  [ "$body" = "hello sqs" ] || fail "SQS: received '$body', expected 'hello sqs'"

  aws sqs delete-message --queue-url "$url" --receipt-handle "$handle"
  aws sqs delete-queue --queue-url "$url"
}

# --- SNS: topic, SQS subscription, publish, delivery ------------------------
# Checks that SNS delivers to SQS, the most common pairing, so it needs SQS too.
check_sns() {
  local topic queue_url queue_arn
  topic="$(aws sns create-topic --name "smoke-test-topic-$$" --query TopicArn --output text)"
  queue_url="$(aws sqs create-queue --queue-name "smoke-test-sns-queue-$$" --query QueueUrl --output text)"
  queue_arn="$(aws sqs get-queue-attributes --queue-url "$queue_url" \
    --attribute-names QueueArn --query 'Attributes.QueueArn' --output text)"

  # As in real AWS, a queue only accepts messages from SNS if its access policy
  # allows it. Without this, the emulator withholds the notification.
  local policy
  policy='{"Version":"2012-10-17","Statement":[{"Effect":"Allow",'
  policy+='"Principal":{"Service":"sns.amazonaws.com"},"Action":"sqs:SendMessage",'
  policy+='"Resource":"'"$queue_arn"'","Condition":{"ArnEquals":{"aws:SourceArn":"'"$topic"'"}}}]}'
  # The policy is a JSON string inside JSON, so its quotes are escaped.
  printf '{"Policy":"%s"}' "${policy//\"/\\\"}" > "$WORKDIR/sns-queue-attributes.json"
  aws sqs set-queue-attributes --queue-url "$queue_url" \
    --attributes "file://$WORKDIR/sns-queue-attributes.json"

  aws sns subscribe --topic-arn "$topic" --protocol sqs --notification-endpoint "$queue_arn" \
    --attributes RawMessageDelivery=true >/dev/null
  aws sns publish --topic-arn "$topic" --message "hello sns" >/dev/null

  local body
  body="$(aws sqs receive-message --queue-url "$queue_url" --wait-time-seconds 10 \
    --query 'Messages[0].Body' --output text)"
  [ "$body" = "hello sns" ] || fail "SNS: the queue received '$body', expected 'hello sns'"

  aws sns delete-topic --topic-arn "$topic"
  aws sqs delete-queue --queue-url "$queue_url"
}

# --- KMS: key, encrypt, decrypt ---------------------------------------------
check_kms() {
  local key_id
  key_id="$(aws kms create-key --description "smoke test $$" --query KeyMetadata.KeyId --output text)"

  printf 'hello kms' > "$WORKDIR/plain.txt"
  # The CLI prints the ciphertext as base64; decrypt wants the raw bytes back.
  # (--decode works with both GNU and macOS base64.)
  aws kms encrypt --key-id "$key_id" --plaintext "fileb://$WORKDIR/plain.txt" \
    --query CiphertextBlob --output text | base64 --decode > "$WORKDIR/cipher.bin"

  local decrypted
  decrypted="$(aws kms decrypt --ciphertext-blob "fileb://$WORKDIR/cipher.bin" \
    --query Plaintext --output text | base64 --decode)"
  [ "$decrypted" = "hello kms" ] || fail "KMS: decrypted '$decrypted', expected 'hello kms'"

  aws kms schedule-key-deletion --key-id "$key_id" --pending-window-in-days 7 >/dev/null
}

# --- Secrets Manager: create, read, delete ----------------------------------
check_secretsmanager() {
  local name="smoke-test-secret-$$"
  aws secretsmanager create-secret --name "$name" --secret-string "hello secret" >/dev/null
  local value
  value="$(aws secretsmanager get-secret-value --secret-id "$name" --query SecretString --output text)"
  [ "$value" = "hello secret" ] || fail "Secrets Manager: got '$value', expected 'hello secret'"
  aws secretsmanager delete-secret --secret-id "$name" --force-delete-without-recovery >/dev/null
}

# --- SSM Parameter Store: put, get (decrypted), delete -----------------------
check_ssm() {
  local name="/smoke-test/$$/greeting"
  aws ssm put-parameter --name "$name" --type SecureString --value "hello ssm" >/dev/null
  local value
  value="$(aws ssm get-parameter --name "$name" --with-decryption --query Parameter.Value --output text)"
  [ "$value" = "hello ssm" ] || fail "SSM: got '$value', expected 'hello ssm'"
  aws ssm delete-parameter --name "$name"
}

SERVICES="${SERVICES:-s3 dynamodb sqs sns kms secretsmanager ssm}"
for service in $SERVICES; do
  if ! declare -F "check_$service" >/dev/null; then
    fail "unknown service '$service' in SERVICES. Known: s3 dynamodb sqs sns kms secretsmanager ssm"
  fi
  log "Checking $service"
  "check_$service"
done

# --- Optional: the same kind of checks through AWS SDKs ----------------------
# SDK_TESTS="python node java" also runs tests/sdk/<language> against this emulator.
# The SDKs read the AWS_* variables exported above. Node.js and Java don't read
# AWS_CA_BUNDLE: Node.js gets the certificate through NODE_EXTRA_CA_CERTS, and
# Java through the emulator's truststore.p12 (see tests/sdk/java/pom.xml).
SDK_TESTS="${SDK_TESTS:-}"
# The SDK tests skip when they find no emulator, so they're safe on a laptop.
# Here an emulator is running, so a skip would mean broken setup: make it fail.
export REQUIRE_EMULATOR=1
TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
for sdk in $SDK_TESTS; do
  case "$sdk" in
    python)
      log "SDK: Python (boto3)"
      # --project finds pyproject.toml wherever this script is run from.
      uv run --project "$TESTS_DIR/.." --group sdk \
        python -m unittest discover -s "$TESTS_DIR/sdk/python" -v
      ;;
    node)
      log "SDK: JavaScript v3 (Node.js)"
      (cd "$TESTS_DIR/sdk/node" && npm ci --no-audit --no-fund --silent && NODE_EXTRA_CA_CERTS="$AWS_CA_BUNDLE" npm test)
      ;;
    java)
      log "SDK: Java 2.x (Maven)"
      (cd "$TESTS_DIR/sdk/java" && mvn -B --no-transfer-progress test \
        -Demulator.truststore="$EMU_DIR/truststore.p12")
      ;;
    *)
      fail "unknown SDK '$sdk' in SDK_TESTS. Known: python node java"
      ;;
  esac
done
