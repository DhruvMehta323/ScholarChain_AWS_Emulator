import hashlib
import json
import os
import subprocess
from datetime import datetime, timezone
from pathlib import Path

BUCKET = "scholarchain-bonus-demo"
KEY = "scholarchain/datasets/phase-03/dataset-manifest.yaml"
TABLE = "ScholarChainDatasetProvenance"
ARTIFACT_ID = "scholarchain-phase03-dataset-manifest"

def aws(*args):
    result = subprocess.run(
        ["aws", *args, "--no-cli-pager"],
        capture_output=True,
        text=True,
        check=True,
    )
    return json.loads(result.stdout)

if os.environ.get("AWS_ENDPOINT_URL") != "https://127.0.0.1:9297":
    raise SystemExit("FAIL: Not configured for local emulator")

identity = aws("sts", "get-caller-identity")
if identity["Account"] != "000000000000":
    raise SystemExit("FAIL: Not using the simulated AWS account")

item = aws(
    "dynamodb", "get-item",
    "--table-name", TABLE,
    "--key", json.dumps({"ArtifactId": {"S": ARTIFACT_ID}}),
    "--consistent-read",
).get("Item")

if not item:
    raise SystemExit("FAIL: Provenance record missing")

download = Path("results/verified-manifest.yaml")

aws(
    "s3api", "get-object",
    "--bucket", BUCKET,
    "--key", KEY,
    str(download),
)

local = Path("artifacts/dataset-manifest.yaml")
digest = hashlib.sha256(download.read_bytes()).hexdigest()

checks = {
    "s3_bucket_matches": item["S3Bucket"]["S"] == BUCKET,
    "s3_key_matches": item["S3Key"]["S"] == KEY,
    "sha256_matches": item["SHA256"]["S"] == digest,
    "size_matches": int(item["SizeBytes"]["N"]) == download.stat().st_size,
    "local_copy_matches": local.read_bytes() == download.read_bytes(),
}

evidence = {
    "timestamp_utc": datetime.now(timezone.utc).isoformat(),
    "emulated_account": identity["Account"],
    "bucket": BUCKET,
    "key": KEY,
    "table": TABLE,
    "size_bytes": download.stat().st_size,
    "sha256": digest,
    "checks": checks,
    "result": "PASS" if all(checks.values()) else "FAIL",
}

Path("results/verification.json").write_text(
    json.dumps(evidence, indent=2) + "\n"
)

for name, passed in checks.items():
    print(f"{'PASS' if passed else 'FAIL'}: {name}")

print(f"\nOVERALL: {evidence['result']}")
print("Evidence: results/verification.json")

if not all(checks.values()):
    raise SystemExit(1)
