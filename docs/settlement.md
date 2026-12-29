# A debit can survive a lost reply

[中文](settlement.zh-CN.md) · [Run and verify](../README.md) · [Recorded retry](../examples/settlement-retry.json) · [Recorded fault](../examples/settlement-duplicate.json)

The payer has 100 cents to spend. It reserves 29 cents for job A and 45 for
job B. A third request for 35 is denied while **neither job has been charged**.
B then finishes first. The provider commits A, but the worker dies before the
payer records a receipt. Should a retry create a new transaction?

The [capture program](../scripts/capture_settlement.py) runs these purchases
twice. In one run the provider commits a charge and its lookup entry in one
SQLite transaction. In the other it writes the lookup entry in a second
transaction. In each run the worker exits immediately after committing
the debit. The second run loses the lookup entry. A new worker cannot find
the first charge and commits another one.

## Replay the two journals

Use Lean 4.35.0 from `lean-toolchain` and Python 3.10+ with SQLite. These
commands use no SDK packages, credentials or network connections.

```sh
lake build
out="$(mktemp -d)"
python3 -S scripts/verify_settlement.py examples/settlement-retry.json --write "$out/Retry.lean"
python3 -S scripts/verify_settlement.py examples/settlement-retry.json --verify "$out/Retry.lean"
python3 -S scripts/verify_settlement.py examples/settlement-pending.json --verify examples/proofs/settlement-pending.lean
python3 -S scripts/verify_settlement.py examples/settlement-duplicate.json --verify examples/proofs/settlement-duplicate.lean
```

| Recording | Attempts | Process deaths | Reserved cents | Charged cents | Payer receipts |
|---|---:|---:|---:|---:|---:|
| [Recovered](../examples/proofs/settlement-retry.lean) | 9 | 6 | 74 | 74 | 2 |
| [Still pending](../examples/proofs/settlement-pending.lean) | 4 | 2 | 74 | 29 | 1 |
| [Split commit](../examples/proofs/settlement-duplicate.lean), first failing frame | 7 | 5 | 74 | 103 | 1 |

The last command deliberately returns **1** and reports `duplicate_charge`
at zero-based index 6. The failure proof establishes both a duplicate and
the 100-cent policy overrun. A pending recording can pass while a reservation
remains open. Read the counters independently of the exit status.

| Exit | Meaning for `scripts/verify_settlement.py` |
|---|---|
| 0 | All observed cuts match. The JSON summary describes the final cut. |
| 1 | A domain fault. JSON identifies the first failing cut and shows its actual counters. If requested, the certificate proves the rejection. |
| 2 | Invalid input, stale or changed certificate (`certificate mismatch`), tool or I/O problem. A new output file must be unused. |

With neither flag, the CLI runs the compiled Lean replay. `--write` and
`--verify` also run the Lean kernel with `--trust=0`. The verifier regenerates
the typed data and proof from the input, compares all bytes, and compiles
only the new in-memory reconstruction saved in a private temporary directory.
An external SHA-256 digest binds the exact JSON bytes, including whitespace.
Moving a file keeps the certificate valid. Appending a newline requires a new
certificate. The underlying `payments` JSON-lines API retains its usual
exit-0 convention for validly parsed verdicts including failures.

## Observe the commits again

The committed files were captured with CPython 3.13.2 and SQLite 3.47.1.
The command creates a fresh output directory. It reads the public
[checkout fixture](../examples/checkout.json) for the policy and request
templates. Every resulting JSON file is self-contained.

```sh
work="$(mktemp -d)"
python3 -S scripts/capture_settlement.py --out "$work/observed"
for run in retry pending duplicate; do
  cmp "examples/settlement-$run.json" "$work/observed/settlement-$run.json"
done
```

Each attempt starts a fresh Python process. The payer and provider use
separate on-disk databases with rollback journals and `synchronous=FULL`.
The worker uses `os._exit` at a selected boundary. The parent waits for
termination, opens new database connections, checks integrity and foreign
keys, and reads the tables. It does not use the worker's intended writes
or a Lean prediction as evidence. Temporary databases are discarded.

| Index | Job | Worker exit and last action | Reserved | Charged | Confirmed |
|---:|---|---|---:|---:|---:|
| 0 | A | 70, before reservation commit | 0 | 0 | 0 |
| 1 | A | 71, after reservation commit | 29 | 0 | 0 |
| 2 | B | 72, before provider commit | 74 | 0 | 0 |
| 3 | C | 10, denied | 74 | 0 | 0 |
| 4 | B | 0, finished with transaction 1 | 74 | 45 | 45 |
| 5 | A | 73, after provider commit of transaction 2 | 74 | 74 | 45 |
| 6 | A | 74, before payer receipt commit | 74 | 74 | 45 |
| 7 | A | 75, after payer receipt commit | 74 | 74 | 74 |
| 8 | A | 0, reused local receipt | 74 | 74 | 74 |

All three amounts are quote cents. In the faulty run, indices 0–5 have the
same visible rows. The separate lookup table is outside this projection.
At index 6, transactions 2 and 3 both bill A. The first charge is visible
even though the payer still lacks A's receipt. The [second valid history](../examples/settlement-pending.json)
finishes A but leaves B's 45-cent reservation uncharged.

## Data contract

* `mode` is `settlement`. Supply the [checkout](checkout.md) `policy` and
  opening `usage`. The nonempty `requests` array contains normalized
  `extension`, `quote`, `payment`, `method`, `operationRef`, `order`,
  `accepted` and `verify`. The extension's `info` contains `id` and
  `required`. Checkout verification is a preflight input. There are no
  scripted settlement replies. A cached purchase must match the original
  purchase under its payment ID. Reusing its business ID under a different
  payment ID is refused.
* `frames` is nonempty and chronological. Each item records a zero-based
  `request` index, actual `exitCode` from the table above and `observed`.
  Every observation includes `usage`, all `holds`, all provider `charges`
  and all payer `acknowledgements`. Lists are newest first in their own
  commit order. A hold binds the payment ID, request ID, operation, network,
  asset, recipient, atomic quantity and quoted cents. Charges and
  acknowledgements carry a `bill` of that form and a local integer `tx`.
  Provider rows are numbered consecutively starting at one.
* The JSON adapter rejects duplicate fields, unknown schema fields,
  non-integer numbers and integers outside 0 through 2^53 − 1. Checkout
  atomic amounts and caps use canonical unsigned decimal strings in that
  range. SQL observations use integers. Atomic quantities are never summed
  with cents. The trusted quote links the two units.

## What the kernel proves

[Settlement.lean](../Payments/Settlement.lean) predicts the next state
from each request and process exit and compares the entire observed
projection. [SettlementSafety.lean](../Payments/SettlementSafety.lean)
proves the following for arbitrary accepted histories.

* `sound` gives exact reservation accounting and budget and use limits at
  every cut. Each hold has a bound request, a valid identifier, a positive
  preflight and both AP2 approvals against the usage of all older holds.
  Every provider debit matches a hold. Both payment and business IDs are
  single-use. Each receipt refers to a matching debit. No earlier observed
  row disappears.
* `Covered.dual_limit` bounds spend by the smaller of the exact and
  SDK-converted caps once this history has admitted a reservation.
* `SafeTrace.same_charge` gives equality of the complete debit rows,
  including transaction numbers, whenever two cuts share a payment ID or
  business ID.
* `Covered.balance` splits usage into opening spend, confirmed charges,
  debits awaiting acknowledgement and holds still awaiting a charge.
  All terms are expressed in cents. This accounts for B finishing before A.

The [SQLite differential](../tests/test_settlement.py) recaptures all
three recordings, checks 49 ordered pairs of crash or normal-return sites,
seven split-commit retries, four policy and identity histories, and 291
record edits. [Certificate tests](../tests/test_settlement_evidence.py)
check both accepted proofs, the refusal, 24 malformed inputs, stale and
injected source, and a typed extra debit at index 6 leaving the final
snapshot unchanged. That single edit refutes both acceptance and safety.
The kernel also compares the two recorded runs directly. The atomic and
split versions have identical policy, opening usage, requests, exit schedule
and first six snapshots. The pending history differs from the recovered one.

## Optional SDK preflight check

After the [pinned SDK setup](replay.md), use Node 24 and Python 3.13.

```sh
PYTHON=.venv/bin/python node tests/settlement_sdk.mjs
```

The [comparison](../tests/settlement_sdk.mjs) checks the payment identifier
and offer on all 22 attempts with x402 2.35.0. It passes the preceding SQL
usage to AP2 revision `e1ea56db72` for 11 uncached attempts. All three
35-cent requests at 74 cents of prior usage are refused. The SDKs do not
perform settlement. The first AP2 setup may download the pinned source.
The default SQLite capture and certificate commands remain offline.

## Trust boundary

This experiment uses synthetic purchases under one trusted policy and
principal. It assumes a complete, serialized, authentic history of the
specified projections, trustworthy exit labels, an opening balance disjoint
from the new IDs, trusted quote bindings and an external x402 verification
decision. It covers the observed rows only. The proof cannot detect a hidden
missing lookup entry until it affects the visible history.

The kernel does not verify Python, SQLite, parsing, digests, the operating
system, or persistence under power loss. It makes no claim about unrecorded
attempts, concurrent writers, live money movement, signatures, finality,
delivery or eventual recovery. See [SDK comparison](checkout.md) for
recorded protocol calls and [durable delivery](durable.md) for worker races
and receiver acknowledgements after checkout.
