#!/usr/bin/env bash
# ScholarChain embedding queue + dead-letter queue test on AWS Emulator.
#
# Queue settings are copied from the ScholarChain Terraform
# (~/Desktop/ScholarChain/infra/terraform):
#   modules/platform/main.tf:32-36   DLQ: retention 1209600 s (14 d), SQS-managed SSE;
#                                    visibility and receive wait not set -> AWS defaults 30 s / 0 s
#   modules/platform/main.tf:38-49   main queue: visibility var (300), retention 345600 s (4 d),
#                                    receive wait 20 s, SQS-managed SSE, redrive policy to the DLQ
#   modules/platform/variables.tf:23-26  embedding_visibility_timeout default 300
#   environments/course/main.tf:162  max_receive_count = var.embedding_max_attempts + 1
#   environments/course/variables.tf:117-121  embedding_max_attempts default 3 -> maxReceiveCount 4
#   modules/platform/main.tf:51-57   DLQ redrive-allow policy: byQueue, source = main queue
#   environments/course/variables.tf:105-115  queue names
#
# Message body: the frozen EmbeddingJob example
#   modules/core/src/main/resources/contracts/embedding-job.example.json
# (copied to artifacts/embedding-job.example.json). The worker decodes the
# raw body as an EmbeddingJob (modules/storage/.../EmbeddingQueue.scala:25-26).
#
# Deviation from production: each poison receive passes --visibility-timeout 1
# so the message reappears after 1 s instead of the queue's 300 s. Receives
# otherwise use the queue's 20 s long polling.
#
# Run after: source emulator-env.sh (on a freshly started emulator)

set -u
cd "$(dirname "$0")"

MAIN="scholarchain-embedding-jobs"
DLQ="scholarchain-embedding-jobs-dlq"
MAX_RECEIVE=4
FIXTURE="artifacts/embedding-job.example.json"

if [[ "${AWS_ENDPOINT_URL:-}" != "https://127.0.0.1:9297" ]]; then
    echo "FAIL: Not configured for local emulator (run: source emulator-env.sh)"
    exit 1
fi

TOTAL=0
FAILED=0
check() {
    local name="$1"; shift
    TOTAL=$((TOTAL + 1))
    if "$@"; then echo "PASS: $name"; else echo "FAIL: $name"; FAILED=$((FAILED + 1)); fi
}
info() { echo "INFO: $*"; }
now() { python3 -I -c 'import time; print(f"{time.time():.3f}")'; }
elapsed() { python3 -I -c 'import sys; print(f"{float(sys.argv[2]) - float(sys.argv[1]):.2f}")' "$1" "$2"; }
sha() { printf '%s' "$1" | shasum -a 256 | cut -d' ' -f1; }
attr() {  # attr QUEUE_URL NAME
    aws sqs get-queue-attributes --queue-url "$1" --attribute-names "$2" \
        --query "Attributes.$2" --output text
}
json() {  # json 'python expression over d' < json  -> printed value
    python3 -I -c 'import json,sys; d=json.load(sys.stdin); v=eval(sys.argv[1]); print(v if isinstance(v,str) else json.dumps(v))' "$1"
}

TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

# Poison: the real job shape, deliberately broken so it fails the EmbeddingJob
# contract (EmbeddingRecords.scala:139-167): attempt 0 (must be >= 1), a textHash
# that is not SHA-256, and status "dead_lettered" without a failureReason.
POISON="$(python3 -I - "$FIXTURE" <<'PY'
import json, sys
job = json.load(open(sys.argv[1]))
job["jobId"] = "embed-job-poison-0001"
job["attempt"] = 0
job["documents"][0]["textHash"] = "not-a-sha256"
job["status"] = "dead_lettered"
print(json.dumps(job, separators=(",", ":")))
PY
)"
GOOD="$(python3 -I -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1])), separators=(",", ":")))' "$FIXTURE")"

echo "== Create queues (Terraform settings)"
DLQ_URL="$(aws sqs create-queue --queue-name "$DLQ" --attributes \
    MessageRetentionPeriod=1209600,SqsManagedSseEnabled=true --query QueueUrl --output text)"
DLQ_ARN="$(attr "$DLQ_URL" QueueArn)"

python3 -I - "$DLQ_ARN" "$MAX_RECEIVE" > "$TMPD/main-attrs.json" <<'PY'
import json, sys
print(json.dumps({
    "VisibilityTimeout": "300",
    "MessageRetentionPeriod": "345600",
    "ReceiveMessageWaitTimeSeconds": "20",
    "SqsManagedSseEnabled": "true",
    "RedrivePolicy": json.dumps({"deadLetterTargetArn": sys.argv[1], "maxReceiveCount": int(sys.argv[2])}),
}))
PY
MAIN_URL="$(aws sqs create-queue --queue-name "$MAIN" --attributes "file://$TMPD/main-attrs.json" \
    --query QueueUrl --output text)"
MAIN_ARN="$(attr "$MAIN_URL" QueueArn)"

python3 -I - "$MAIN_ARN" > "$TMPD/dlq-allow.json" <<'PY'
import json, sys
print(json.dumps({"RedriveAllowPolicy": json.dumps({"redrivePermission": "byQueue", "sourceQueueArns": [sys.argv[1]]})}))
PY
aws sqs set-queue-attributes --queue-url "$DLQ_URL" --attributes "file://$TMPD/dlq-allow.json"

aws sqs get-queue-attributes --queue-url "$MAIN_URL" --attribute-names All --output json > "$TMPD/main.json"
aws sqs get-queue-attributes --queue-url "$DLQ_URL" --attribute-names All --output json > "$TMPD/dlq.json"
M() { json "$1" < "$TMPD/main.json"; }
D() { json "$1" < "$TMPD/dlq.json"; }

check "main VisibilityTimeout = 300" test "$(M 'd["Attributes"]["VisibilityTimeout"]')" = "300"
check "main MessageRetentionPeriod = 345600" test "$(M 'd["Attributes"]["MessageRetentionPeriod"]')" = "345600"
check "main ReceiveMessageWaitTimeSeconds = 20" test "$(M 'd["Attributes"]["ReceiveMessageWaitTimeSeconds"]')" = "20"
check "main RedrivePolicy -> DLQ, maxReceiveCount = $MAX_RECEIVE" test \
    "$(M 'json.loads(d["Attributes"]["RedrivePolicy"])["deadLetterTargetArn"] + " " + str(json.loads(d["Attributes"]["RedrivePolicy"])["maxReceiveCount"])')" \
    = "$DLQ_ARN $MAX_RECEIVE"
check "DLQ MessageRetentionPeriod = 1209600" test "$(D 'd["Attributes"]["MessageRetentionPeriod"]')" = "1209600"
check "DLQ RedriveAllowPolicy byQueue from main" test \
    "$(D 'json.loads(d["Attributes"]["RedriveAllowPolicy"])["redrivePermission"] + " " + json.loads(d["Attributes"]["RedriveAllowPolicy"])["sourceQueueArns"][0]')" \
    = "byQueue $MAIN_ARN"
info "SqsManagedSseEnabled main=$(M 'd["Attributes"].get("SqsManagedSseEnabled", "<absent>")') dlq=$(D 'd["Attributes"].get("SqsManagedSseEnabled", "<absent>")')"
info "DLQ defaults VisibilityTimeout=$(D 'd["Attributes"]["VisibilityTimeout"]') ReceiveMessageWaitTimeSeconds=$(D 'd["Attributes"]["ReceiveMessageWaitTimeSeconds"]')"

STARTING="$(attr "$MAIN_URL" ApproximateNumberOfMessages) $(attr "$DLQ_URL" ApproximateNumberOfMessages)"
if [[ "$STARTING" != "0 0" ]]; then
    echo "HINT: queues are not empty ($STARTING); restart the container to start from scratch."
fi

echo "== Poison message: $MAX_RECEIVE receives without delete"
POISON_ID="$(aws sqs send-message --queue-url "$MAIN_URL" --message-body "$POISON" \
    --query MessageId --output text)"
info "sent poison MessageId $POISON_ID (body sha256 $(sha "$POISON"))"

for i in $(seq 1 "$MAX_RECEIVE"); do
    T0="$(now)"
    aws sqs receive-message --queue-url "$MAIN_URL" --visibility-timeout 1 \
        --attribute-names ApproximateReceiveCount --output json > "$TMPD/r$i.json"
    T1="$(now)"
    GOT_ID="$(json 'd.get("Messages", [{}])[0].get("MessageId", "")' < "$TMPD/r$i.json" 2>/dev/null || true)"
    COUNT="$(json 'd.get("Messages", [{}])[0].get("Attributes", {}).get("ApproximateReceiveCount", "")' < "$TMPD/r$i.json" 2>/dev/null || true)"
    check "receive $i returns poison with ApproximateReceiveCount=$i (got ${COUNT:-none}, $(elapsed "$T0" "$T1") s)" \
        test "$GOT_ID $COUNT" = "$POISON_ID $i"
done

# Receive number $((MAX_RECEIVE + 1)) exceeds maxReceiveCount: SQS moves the message
# to the DLQ instead of returning it. Uses the queue's 20 s long poll.
T0="$(now)"
aws sqs receive-message --queue-url "$MAIN_URL" --output json > "$TMPD/r-final.json"
T1="$(now)"
FINAL_N="$(json 'len(d.get("Messages", []))' < "$TMPD/r-final.json" 2>/dev/null || echo 0)"
check "receive $((MAX_RECEIVE + 1)) returns nothing from main queue (waited $(elapsed "$T0" "$T1") s)" \
    test "$FINAL_N" = "0"

T_MOVE="$(now)"
DLQ_VISIBLE=""
for _ in $(seq 1 30); do
    DLQ_VISIBLE="$(attr "$DLQ_URL" ApproximateNumberOfMessages)"
    [[ "$DLQ_VISIBLE" == "1" ]] && break
done
T_SEEN="$(now)"
check "DLQ ApproximateNumberOfMessages = 1 (after $(elapsed "$T_MOVE" "$T_SEEN") s of polling)" \
    test "$DLQ_VISIBLE" = "1"
check "main queue empty (visible $(attr "$MAIN_URL" ApproximateNumberOfMessages), in flight $(attr "$MAIN_URL" ApproximateNumberOfMessagesNotVisible))" \
    test "$(attr "$MAIN_URL" ApproximateNumberOfMessages) $(attr "$MAIN_URL" ApproximateNumberOfMessagesNotVisible)" = "0 0"

aws sqs receive-message --queue-url "$DLQ_URL" --visibility-timeout 0 --wait-time-seconds 5 \
    --attribute-names All --output json > "$TMPD/dlq-msg.json"
DLQ_BODY="$(json 'd["Messages"][0]["Body"]' < "$TMPD/dlq-msg.json" 2>/dev/null || true)"
check "DLQ message body is the poison job (sha256 match)" test "$(sha "$DLQ_BODY")" = "$(sha "$POISON")"
info "DLQ MessageId $(json 'd["Messages"][0]["MessageId"]' < "$TMPD/dlq-msg.json" 2>/dev/null) (original $POISON_ID)"
info "DLQ message ApproximateReceiveCount=$(json 'd["Messages"][0]["Attributes"].get("ApproximateReceiveCount")' < "$TMPD/dlq-msg.json" 2>/dev/null) DeadLetterQueueSourceArn=$(json 'd["Messages"][0]["Attributes"].get("DeadLetterQueueSourceArn", "<absent>")' < "$TMPD/dlq-msg.json" 2>/dev/null)"

echo "== Good message: send, receive, delete"
GOOD_ID="$(aws sqs send-message --queue-url "$MAIN_URL" --message-body "$GOOD" --query MessageId --output text)"
aws sqs receive-message --queue-url "$MAIN_URL" --output json > "$TMPD/good.json"
GOT_ID="$(json 'd["Messages"][0]["MessageId"]' < "$TMPD/good.json" 2>/dev/null || true)"
GOT_BODY="$(json 'd["Messages"][0]["Body"]' < "$TMPD/good.json" 2>/dev/null || true)"
check "good job received intact (MessageId and body match)" \
    test "$GOT_ID $(sha "$GOT_BODY")" = "$GOOD_ID $(sha "$GOOD")"
RECEIPT="$(json 'd["Messages"][0]["ReceiptHandle"]' < "$TMPD/good.json" 2>/dev/null || true)"
check "good job deleted" aws sqs delete-message --queue-url "$MAIN_URL" --receipt-handle "$RECEIPT"
check "main queue empty after delete (visible, in flight = $(attr "$MAIN_URL" ApproximateNumberOfMessages), $(attr "$MAIN_URL" ApproximateNumberOfMessagesNotVisible))" \
    test "$(attr "$MAIN_URL" ApproximateNumberOfMessages) $(attr "$MAIN_URL" ApproximateNumberOfMessagesNotVisible)" = "0 0"
check "DLQ still holds only the poison message" test "$(attr "$DLQ_URL" ApproximateNumberOfMessages)" = "1"

echo
if [[ "$FAILED" -eq 0 ]]; then
    echo "OVERALL: PASS ($TOTAL/$TOTAL checks)"
else
    echo "OVERALL: FAIL ($((TOTAL - FAILED))/$TOTAL checks passed)"
    exit 1
fi
