#!/usr/bin/env bash
# Creates the ScholarChain S3 bucket and DynamoDB table in a freshly started
# AWS Emulator, uploads the dataset manifest, and runs the positive and
# negative tests from the report. Run after: source emulator-env.sh
# Then run: python3 verify-provenance.py

set -u
cd "$(dirname "$0")"

BUCKET="scholarchain-bonus-demo"
KEY="scholarchain/datasets/phase-03/dataset-manifest.yaml"
TABLE="ScholarChainDatasetProvenance"
ARTIFACT_ID="scholarchain-phase03-dataset-manifest"
LOCAL="artifacts/dataset-manifest.yaml"
ITEM="artifacts/provenance-item.json"
MISSING_KEY="scholarchain/datasets/phase-03/does-not-exist.yaml"

if [[ "${AWS_ENDPOINT_URL:-}" != "https://127.0.0.1:9297" ]]; then
    echo "FAIL: Not configured for local emulator (run: source emulator-env.sh)"
    exit 1
fi

TOTAL=0
FAILED=0
check() {  # check "name" <command that succeeds when the test passes>
    local name="$1"; shift
    TOTAL=$((TOTAL + 1))
    if "$@"; then
        echo "PASS: $name"
    else
        echo "FAIL: $name"
        FAILED=$((FAILED + 1))
    fi
}

sha256() { shasum -a 256 "$1" | cut -d' ' -f1; }
filesize() { wc -c < "$1" | tr -d ' '; }
item_field() {  # item_field FIELD TYPE  -> value from provenance-item.json
    python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]][sys.argv[3]])' "$ITEM" "$1" "$2"
}

EXPECTED_SHA="$(item_field SHA256 S)"
EXPECTED_SIZE="$(item_field SizeBytes N)"
TMP="$(mktemp)"
ERR="$(mktemp)"
trap 'rm -f "$TMP" "$ERR"' EXIT

echo "== Emulator"
check "health endpoint returns ok" \
    test "$(curl -s --cacert "$AWS_CA_BUNDLE" "$AWS_ENDPOINT_URL/__admin/health")" = "ok"
check "simulated account is 000000000000" \
    test "$(aws sts get-caller-identity --query Account --output text)" = "000000000000"

echo "== S3"
if ! aws s3api create-bucket --bucket "$BUCKET" > /dev/null 2> "$ERR"; then
    cat "$ERR"
    echo "HINT: the emulator is not empty; restart the container to start from scratch."
fi
check "bucket $BUCKET created" \
    bash -c 'aws s3api head-bucket --bucket "$1" > /dev/null' _ "$BUCKET"

aws s3api put-object --bucket "$BUCKET" --key "$KEY" --body "$LOCAL" > /dev/null
aws s3api get-object --bucket "$BUCKET" --key "$KEY" "$TMP" > /dev/null
check "downloaded size is $EXPECTED_SIZE bytes" test "$(filesize "$TMP")" = "$EXPECTED_SIZE"
check "downloaded SHA-256 matches provenance record" test "$(sha256 "$TMP")" = "$EXPECTED_SHA"
check "downloaded bytes match local artifact" cmp -s "$TMP" "$LOCAL"

aws s3api put-object --bucket "$BUCKET" --key "$KEY" --body "$LOCAL" > /dev/null
# Count Contents explicitly: the emulator omits KeyCount in list-objects-v2.
COUNT="$(aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "scholarchain/datasets/phase-03/" \
    --query 'length(Contents)' --output text)"
check "repeat upload leaves 1 object at prefix (found $COUNT)" test "$COUNT" = "1"

aws s3api head-object --bucket "$BUCKET" --key "$MISSING_KEY" > /dev/null 2> "$ERR"
RC=$?
check "missing object returns 404 (exit $RC)" \
    bash -c '[[ "$1" == 254 ]] && grep -q "404" "$2"' _ "$RC" "$ERR"

echo "== DynamoDB"
aws dynamodb create-table --table-name "$TABLE" \
    --attribute-definitions AttributeName=ArtifactId,AttributeType=S \
    --key-schema AttributeName=ArtifactId,KeyType=HASH \
    --billing-mode PAY_PER_REQUEST > /dev/null 2> "$ERR" || cat "$ERR"
aws dynamodb wait table-exists --table-name "$TABLE"
STATUS="$(aws dynamodb describe-table --table-name "$TABLE" --query Table.TableStatus --output text)"
check "table $TABLE is ACTIVE (status $STATUS)" test "$STATUS" = "ACTIVE"

put_item() {
    aws dynamodb put-item --table-name "$TABLE" --item "file://$ITEM" \
        --condition-expression "attribute_not_exists(ArtifactId)" > /dev/null 2> "$ERR"
}

put_item
RC=$?
check "first conditional write succeeds (exit $RC)" test "$RC" = "0"

STORED="$(aws dynamodb get-item --table-name "$TABLE" --consistent-read \
    --key "{\"ArtifactId\": {\"S\": \"$ARTIFACT_ID\"}}" \
    --query 'Item.[S3Bucket.S, S3Key.S, SHA256.S, SizeBytes.N]' --output text)"
check "consistent read returns expected provenance fields" \
    test "$STORED" = "$(printf '%s\t%s\t%s\t%s' "$BUCKET" "$KEY" "$EXPECTED_SHA" "$EXPECTED_SIZE")"

put_item
RC=$?
check "duplicate write rejected with ConditionalCheckFailedException (exit $RC)" \
    bash -c '[[ "$1" == 254 ]] && grep -q ConditionalCheckFailedException "$2"' _ "$RC" "$ERR"

echo
if [[ "$FAILED" -eq 0 ]]; then
    echo "OVERALL: PASS ($TOTAL/$TOTAL checks)"
else
    echo "OVERALL: FAIL ($((TOTAL - FAILED))/$TOTAL checks passed)"
    exit 1
fi
