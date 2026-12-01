# ScholarChain: AWS Emulator Integration and Experimental Evaluation

**Course:** CS 441 — Cloud Computing  
**Experiment dates:** November 20, 2026 (S3 and DynamoDB); November 30, 2026 (SQS dead-letter queue, scripted re-run of everything)  
**Project:** ScholarChain  
**Bonus:** AWS Emulator Experiment (+5 points)

## 1. Objective

The objective of this experiment was to evaluate whether AWS Emulator could support meaningful local testing of ScholarChain's cloud workflows without provisioning actual AWS resources.

ScholarChain processes scholarly publication datasets, including DBLP and related metadata sources. Reproducibility requires that dataset artifacts remain intact and that provenance metadata accurately identifies the corresponding stored objects. The embedding pipeline also depends on an SQS work queue whose dead-letter queue (DLQ) catches jobs that keep failing.

This experiment tested:

- Amazon S3-compatible object storage, for dataset artifacts.
- DynamoDB-compatible metadata storage, for provenance records.
- Consistency checks across S3 and DynamoDB.
- SQS with a redrive policy and DLQ, configured exactly like ScholarChain's production embedding queue.

## 2. Environment and Installation

The experiment was executed locally on an Apple Silicon macOS computer using:

- Docker Engine 29.1.3
- AWS CLI 2.34.1
- Python 3.14.2
- AWS Emulator 1.0.533 (release 2026.11.19, commit `ec5f6fb`), RPM `aws-emulator-1.0.533-1.aarch64`
- Amazon Linux 2023 minimal container
- Local HTTPS endpoint: `https://127.0.0.1:9297`
- Simulated AWS account: `000000000000`
- AWS region: `us-east-1`

A Docker image was constructed by installing the AWS Emulator ARM64 RPM in an Amazon Linux container (`Dockerfile`). The emulator ran in Docker with its HTTPS endpoint published on the host's loopback interface. The Dockerfile downloads the `LTS/latest` package, so rebuilding the image later may install a newer emulator version than the one listed above.

The emulator writes fresh credentials and a CA certificate for each run into `~/.aws/emulator/9297/`, which is mounted into the container:

```bash
docker build --platform linux/arm64 -t scholarchain-aws-emulator .
docker run -d --rm --name scholarchain-emulator --platform linux/arm64 \
  --memory=2g --memory-swap=2g -p 127.0.0.1:9297:9297 \
  -e HOME="$HOME" -v "$HOME/.aws/emulator:$HOME/.aws/emulator" \
  scholarchain-aws-emulator -p 9297
source emulator-env.sh
./run-all.sh
```

`emulator-env.sh` points AWS CLI at the emulator's endpoint, credentials, configuration file and certificate authority. Every script refuses to run unless `AWS_ENDPOINT_URL` is the local emulator, and the simulated account identity is checked with AWS STS before any writes.

## 3. Components Tested and Test Architecture

All experiments start from an empty emulator and are fully scripted:

| Script | What it does |
|---|---|
| `setup-resources.sh` | Creates the S3 bucket and DynamoDB table, uploads the manifest, and runs the S3 and DynamoDB positive and negative tests |
| `verify-provenance.py` | Cross-checks S3 against DynamoDB and writes `results/verification.json` |
| `sqs-dlq-test.sh` | Creates the embedding queue and DLQ with production settings and runs the poison-message and good-message tests |
| `run-all.sh` | Runs the three scripts in order and prints an overall PASS/FAIL |

### 3.1 S3 and DynamoDB (dataset provenance)

The experiment used an actual ScholarChain Phase 3 dataset manifest.

**Artifact:** `dataset-manifest.yaml`  
**Artifact size:** 34,913 bytes  
**S3 bucket:** `scholarchain-bonus-demo`  
**S3 key:** `scholarchain/datasets/phase-03/dataset-manifest.yaml`  
**DynamoDB table:** `ScholarChainDatasetProvenance`  
**SHA-256:** `df63cbc599c98afb5b257d378932f7bf632ca11ade25bb43a29f7021937ac9c6`

The S3 object stored the dataset manifest. The DynamoDB item (`artifacts/provenance-item.json`) stored its identifier, bucket, object key, SHA-256 digest, byte size, and experiment description.

### 3.2 SQS embedding queue and DLQ

The queue settings were copied from ScholarChain's Terraform (`infra/terraform` in the ScholarChain repository). The same values appear in the Terraform state recorded after deployment to real AWS (`environments/course/terraform.tfstate.backup:12531-12626`).

| Setting | Value | Source (ScholarChain repo, `infra/terraform/`) |
|---|---|---|
| Main queue name | `scholarchain-embedding-jobs` | `environments/course/variables.tf:105-109` |
| DLQ name | `scholarchain-embedding-jobs-dlq` | `environments/course/variables.tf:111-115` |
| Main visibility timeout | 300 s | `modules/platform/main.tf:40`, default in `modules/platform/variables.tf:23-26` |
| Main retention | 345,600 s (4 days) | `modules/platform/main.tf:41` |
| Main receive wait (long polling) | 20 s | `modules/platform/main.tf:42` |
| Redrive `maxReceiveCount` | 4 (= `embedding_max_attempts` 3 + 1) | `environments/course/main.tf:162`, `environments/course/variables.tf:117-121`, redrive policy at `modules/platform/main.tf:45-48` |
| DLQ retention | 1,209,600 s (14 days) | `modules/platform/main.tf:34` |
| DLQ visibility and receive wait | not set, so the AWS defaults apply (30 s, 0 s) | `modules/platform/main.tf:32-36` |
| DLQ redrive-allow policy | `byQueue`, source is the main queue only | `modules/platform/main.tf:51-57` |
| Encryption | SQS-managed SSE on both queues | `modules/platform/main.tf:35`, `:43` |

**Message shape.** The worker decodes each message body directly as an `EmbeddingJob` (`modules/storage/src/main/scala/scholarchain/storage/EmbeddingQueue.scala:25-26`, whose fields are defined in `modules/core/src/main/scala/scholarchain/core/EmbeddingRecords.scala:123-133`). The test uses the repository's frozen example `modules/core/src/main/resources/contracts/embedding-job.example.json`, copied to `artifacts/embedding-job.example.json`:

- **Good message:** the example job, unchanged.
- **Poison message:** the same job, deliberately broken so that it violates the `EmbeddingJob` contract (`EmbeddingRecords.scala:139-167`). `attempt` is set to 0 (it must be at least 1), `textHash` is not a SHA-256 digest, and `status` is `dead_lettered` without the required `failureReason`.

**Simulating a failing consumer.** There is no ScholarChain worker in this test. The script plays a consumer that keeps failing: it receives the poison message `maxReceiveCount` (4) times and never deletes it. **Deviation from production:** each of those receives passes `--visibility-timeout 1`, so the message reappears after 1 second instead of after the queue's 300 seconds. All other receives use the queue's own 20-second long polling.

## 4. Experiments and Observed Results

Results from the clean run on November 30, 2026: a fresh container, then `source emulator-env.sh`, then `./run-all.sh`. In total, 35 of 35 checks passed.

| # | Test | Observed outcome | Result |
|---|---|---|---|
| 1 | Emulator health check | HTTPS health endpoint returned `ok` | PASS |
| 2 | Simulated AWS identity | STS returned account `000000000000` | PASS |
| 3 | S3 bucket creation | `head-bucket` succeeded | PASS |
| 4 | S3 upload and download: size | 34,913 bytes retrieved | PASS |
| 5 | S3 integrity: SHA-256 | Downloaded digest matched the provenance record | PASS |
| 6 | S3 integrity: bytes | Downloaded file was byte-identical to the original | PASS |
| 7 | Repeated S3 upload | One object visible at the prefix | PASS |
| 8 | Missing S3 object (negative) | HTTP 404, AWS CLI exit status 254 | PASS |
| 9 | DynamoDB table creation | Table reached `ACTIVE` | PASS |
| 10 | Conditional DynamoDB insertion | First write succeeded, exit status 0 | PASS |
| 11 | Consistent DynamoDB retrieval | Bucket, key, SHA-256 and size matched | PASS |
| 12 | Duplicate DynamoDB insertion (negative) | `ConditionalCheckFailedException`, exit status 254 | PASS |
| 13–17 | Cross-service verification (`verify-provenance.py`) | Bucket, key, SHA-256, size and local copy all matched | PASS (5/5) |
| 18–21 | SQS main queue attributes | Visibility timeout 300, retention 345,600, receive wait 20, redrive to the DLQ with `maxReceiveCount` 4 | PASS (4/4) |
| 22–23 | SQS DLQ attributes | Retention 1,209,600; redrive-allow `byQueue` from the main queue | PASS (2/2) |
| 24–27 | Poison message, receives 1–4 (no delete) | Same `MessageId` each time; `ApproximateReceiveCount` 1, 2, 3, 4 | PASS (4/4) |
| 28 | Poison message, receive 5 | Main queue returned nothing after the full 20 s long poll; the message was moved instead | PASS |
| 29 | DLQ depth | `ApproximateNumberOfMessages` = 1 on the first poll after the move | PASS |
| 30 | Main queue after redrive | 0 visible, 0 in flight | PASS |
| 31 | DLQ message content | Body SHA-256 identical to the poison message | PASS |
| 32 | Good message received | `MessageId` and body matched what was sent | PASS |
| 33 | Good message deleted | `delete-message` succeeded | PASS |
| 34 | Main queue after delete | 0 visible, 0 in flight | PASS |
| 35 | DLQ unchanged | Still exactly 1 message, the poison job | PASS |

Additional observations, printed as `INFO` lines and not asserted:

- `SqsManagedSseEnabled` was `true` on both queues, and the DLQ reported the default visibility timeout of 30 s and receive wait of 0 s.
- The message in the DLQ kept its original `MessageId`. It reported `ApproximateReceiveCount` = 5 and `DeadLetterQueueSourceArn` = the main queue's ARN.

Both negative tests (the duplicate DynamoDB insertion and the missing S3 object) were intentionally rejected, which is the expected and correct behavior. The S3 repeat-upload test verified the final visible object state, not whether the service internally deduplicated requests.

## 5. Cross-Service Consistency

`verify-provenance.py`:

1. Confirmed the simulated AWS account.
2. Retrieved the provenance record from DynamoDB using a consistent read.
3. Downloaded the dataset manifest from S3.
4. Computed the downloaded object's SHA-256 digest.
5. Compared its bucket, key, digest, byte size and file contents against the expected values.

All five verification checks passed. The program writes `results/verification.json` as machine-readable evidence.

## 6. Differential Comparison: Emulator SQS vs. Real AWS

ScholarChain's embedding queue ran on real AWS (`us-east-2`) during the Phase 14 and Phase 15 experiments. The evidence below comes from that repository. **No real-AWS numbers were invented; where something was not measured on real AWS, the table says so.**

**Real-AWS evidence available:**

- **DLQ depth 2, main queue empty**, observed on 2026-11-26 at 22:48:17Z. The worker's counters for the run were `{"batches":258,"written":9968,"retried":54,"deadLettered":2}` (`docs/agent-runs/phase-14/observed/live-state-20261126T224817Z.txt:9-12`).
- CloudWatch for experiment C: the DLQ's `NumberOfMessagesSent` summed to 2, cause unknown (finding F14-16). On the main queue, 258 messages were sent against 204 jobs enqueued, and 258 were received and deleted (`experiments/results/aws/SUMMARY.md:32-34`).
- Finding F14-16: the 2 jobs (32 documents) were dead-lettered with no logged reason, so 9,968 of 10,000 vectors exist (`docs/agent-runs/phase-14/agent-report.md:915`).
- **The poison-message drill was not run on real AWS.** Experiment F used an ECS stop-task on the retrieval service instead (`experiments/results/exp-f-failure-recovery/p15c-f1/derived-exp-f-summary.json`). The F run did not collect SQS or DLQ depth (`experiments/results/aws/SUMMARY-v2.md:32`).

| Aspect | Emulator (this experiment) | Real AWS (ScholarChain evidence) | Verdict |
|---|---|---|---|
| Queue configuration | Accepted every Terraform value; `get-queue-attributes` returned them unchanged | The same values are in the post-deploy Terraform state (`terraform.tfstate.backup:12531-12626`) | **Matched** (configuration only) |
| Redrive-allow policy and SSE | Accepted and reported | Present in the deployed state | **Matched** (configuration only) |
| Messages reaching the DLQ | Moved by **SQS redrive** on the 5th receive (`maxReceiveCount` 4) | 2 messages reached the DLQ. The worker's own counter `deadLettered: 2` matches that count, which fits the worker's own dead-letter path. ScholarChain's worker sends DLQ messages itself and is granted `sqs:SendMessage` on the DLQ (`infra/terraform/INFRA-CONTRACTS.md:66`, `:167`). | **Different mechanism.** The repo has no evidence that SQS redrive itself ever fired on real AWS, so the emulator's redrive behavior could not be compared. |
| Final state | Main queue 0/0, DLQ 1 | Main queue 0/0, DLQ 2 | Same final pattern (backlog drained, failures parked in the DLQ). The counts differ because the inputs differ. |
| Moved message attributes (same `MessageId`, `ApproximateReceiveCount` 5, `DeadLetterQueueSourceArn`) | Observed | Not measured on real AWS | Unknown |
| `ApproximateNumberOfMessages` lag | DLQ showed 1 on the first poll (0.41 s, which is one CLI call) | Not measured on real AWS. Only 1-minute CloudWatch aggregates exist, and they cannot show second-level lag. | Unknown. The emulator looked strongly consistent, while AWS documents these counts as approximate, so do not rely on immediate accuracy. |
| Long polling | An empty receive waited the full 20 s (20.33 s) | Not measured on real AWS | Unknown |
| Visibility timeout and redelivery timing | A 1 s per-receive override was honored; redelivery took about 1 s | Not measured on real AWS (production uses 300 s) | Unknown |
| Account and region | `000000000000`, `us-east-1` | Real account, `us-east-2` | **Different** by design. ARNs and URLs differ, so code must take them from configuration, as ScholarChain does. |

**Conclusion of the comparison.** The emulator reproduced ScholarChain's queue configuration exactly, and it gives a working model of SQS redrive that is useful for testing the redrive safety net locally. The real-AWS DLQ messages were most likely placed there by the worker's own dead-letter logic, not by redrive, so the emulator's redrive behavior has no direct real-AWS counterpart in the evidence. Timing and the lag of the approximate counts remain unverified on real AWS.

## 7. Limitations

- **Emulated, not deployed.** Successful local results do not establish identical behavior under real AWS network configurations, service limits, concurrency, latency, durability or pricing.
- **No IAM evaluation.** The emulator signs requests with its own generated keys. ScholarChain's least-privilege IAM policies (for example, the worker's send-only access to the DLQ) were not evaluated.
- **In-memory only.** State does not survive a container restart. Every run starts from empty, which is why the scripts recreate all resources.
- **Not for load testing.** One small artifact, one provenance record and two SQS messages were used. No throughput, large-object, concurrency, autoscaling or scaling behavior was measured, and the emulator's timings do not represent AWS latency.
- **Services not tested:** Amazon Neptune (graph store), Amazon S3 Vectors (vector indexes) and Amazon Bedrock (embedding and LLM models). These are central to ScholarChain but were outside this experiment.
- **No ScholarChain code under test.** AWS APIs were exercised through AWS CLI and Python with real ScholarChain data and message shapes. ScholarChain's Scala storage adapters, its embedding worker, and the Hadoop → Spark → AWS pipeline were not run against the emulator.
- **Shortened visibility timeout.** The DLQ test used a 1 s per-receive visibility timeout instead of the production 300 s, to keep the run short.
- **Missing S3 metadata.** The emulator's `list-objects-v2` response omitted `KeyCount`, although the `Contents` array contained the stored artifact. The scripts count `Contents` explicitly, which shows why clients should not depend on optional response metadata.

## 8. Conclusion

AWS Emulator supported meaningful local integration testing of three ScholarChain cloud workflows: S3 object storage for dataset artifacts, DynamoDB provenance metadata, and the SQS embedding queue with its dead-letter queue.

The experiments demonstrated:

- Exact artifact retrieval and checksum integrity.
- The visible state after a repeat write.
- The missing-object error.
- Conditional-write enforcement.
- Consistency between S3 and DynamoDB.
- The production queue configuration accepted unchanged.
- Correct redrive of a poison embedding job to the DLQ after `maxReceiveCount` receives.
- A clean send, receive and delete cycle for a valid job.

AWS Emulator is useful for early validation and debugging without provisioning cloud resources for every test. The differential comparison shows where it stops: it matches configuration, but timing, approximate counts and IAM must still be validated on real AWS. It complements, but does not replace, testing against real AWS services.

## 9. Demonstration and Supporting Evidence

**YouTube demonstration:** https://youtu.be/53wp12VyL2k

**Supporting files:**

- `Dockerfile`
- `emulator-env.sh`
- `setup-resources.sh`
- `verify-provenance.py`
- `sqs-dlq-test.sh`
- `run-all.sh`
- `artifacts/dataset-manifest.yaml`
- `artifacts/provenance-item.json`
- `artifacts/embedding-job.example.json`
- `results/verification.json`

The demonstration shows:

- The emulator starting from an empty state, and its local endpoint.
- `run-all.sh` creating the S3, DynamoDB and SQS resources and printing every PASS/FAIL line.
- The poison message moving to the DLQ.
- The limitations of local emulation.
