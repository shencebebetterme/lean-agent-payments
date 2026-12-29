#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
export LEAN_NUM_THREADS="${LEAN_NUM_THREADS:-4}"
lake build
lake env lean -DwarningAsError=true tests/Examples.lean
lake env lean -DwarningAsError=true tests/Audit.lean
lake env leanchecker Payments Main
python3 tests/test_cli.py
python3 tests/test_durable.py
python3 tests/test_journal.py
python3 -B tests/test_checkout_evidence.py
python3 -B -S tests/test_settlement.py
python3 -B -S tests/test_settlement_evidence.py
