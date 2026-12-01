#!/usr/bin/env bash
# Runs the whole AWS Emulator experiment against a freshly started emulator.
# Run after: source emulator-env.sh
set -u
cd "$(dirname "$0")"

status=0
run() {
    echo
    echo "################ $*"
    "$@" || status=1
}

run ./setup-resources.sh
run python3 verify-provenance.py
run ./sqs-dlq-test.sh

echo
if [[ "$status" -eq 0 ]]; then echo "RUN-ALL: PASS"; else echo "RUN-ALL: FAIL"; fi
exit "$status"
