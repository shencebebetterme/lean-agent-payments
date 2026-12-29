# When delivery succeeds but the acknowledgement is lost

[中文版](durable.zh-CN.md) · [Runnable example](../examples/durable.json) · [Checkout assumptions](checkout.md)

Two workers read the same budget. Red reserves 29 cents and obtains a ticket.
Blue cannot commit its older snapshot. The receiver then performs the operation
but the process exits before it can acknowledge it. After restart the ticket is
still in the sender's outbox. Can it be delivered again without applying the
effect a second time?

```sh
lake build
.lake/build/bin/payments examples/durable.json | python3 -c '
import json,sys
r=json.load(sys.stdin)
for i,s in enumerate(r["timeline"]):
    print(i, s["status"], s["usage"]["spent"], s["received"], s["acked"])'
```

| Event index | Result | Cents reserved | Receiver effects | Acknowledgements |
|---|---|---:|---:|---:|
| 0, 1 | Two prepared workers | 0 | 0 | 0 |
| 2, 3 | Red obtains the only fresh permit. Blue is stale. | 29 | 0 | 0 |
| 4–6 | Restart. The same checkout hits the cache. | 29 | 0 | 0 |
| 7 | Premature acknowledgement refused | 29 | 0 | 0 |
| 8 | Receiver commits | 29 | 1 | 0 |
| 9, 10 | Restart and duplicate delivery | 29 | 1 | 0 |
| 11 | Acknowledgement removes the ticket from the outbox | 29 | 1 | 1 |

A payment ID, a business request ID and a network/transaction pair each
permit at most one receiver effect in this model. The receiver commits the
effect and its deduplication record atomically. If a service separately
performs an irreversible operation before recording the receipt, the proof
does not apply to that operation.

## Persist a synthetic run locally

Use a fresh directory, Python 3.10+ with SQLite, and the built Lean executable.
No Node packages, wallet or network are needed.

```sh
work=$(mktemp -d)
python3 scripts/journal.py create "$work/demo.sqlite" examples/durable.json > "$work/first.json"
python3 scripts/journal.py append "$work/demo.sqlite" examples/redeliver.json > "$work/retry.json"
python3 scripts/journal.py show "$work/demo.sqlite" > "$work/final.json"
python3 - "$work/retry.json" <<'PY'
import json,sys
with open(sys.argv[1]) as f:
    r=json.load(f)
print([s["status"] for s in r["timeline"]], r["usage"], len(r["received"]))
PY
```

Expect `duplicate_delivery`, `already_acked`, one use, 29 cents and one
receiver effect. `create` refuses to replace an existing file. `append`
accepts only a batch with `submissions` and `events`. Supply a file or `-`
for stdin. The [host](../scripts/journal.py) locks the database for a writer
before reading the checkpoint, asks Lean to replay it, checks that the
accepted prefix is unchanged and appends the new writes. Each process starts
with an empty worker pool. Keep prepare and commit in the same batch.
`show` rechecks a read-only snapshot.

The local host commits **a whole batch** at once, so a malformed document
cannot save a partial batch. A refused event is a normal diagnostic and leaves
the durable state unchanged. Use separate batches to persist particular cut
points. The independent tests below exercise per-write process exits.

## Input contract

The Lean CLI takes four fields. Use `mode` equal to `"durable"` and the
following objects from the [fixture](../examples/durable.json).

* `checkpoint` contains `policy`, `usage` and `log`. Usage is the opening
  AP2 snapshot before the first log entry. The initial log is empty. Keep
  the entire returned checkpoint unchanged when resuming.
* `submissions` holds [checkout inputs](checkout.md#input-boundary). A
  zero-based index refers only to the current batch. The log retains complete
  admitted submissions, so indices can be reused in a later batch.
* `events` is a chronological interleaving of worker and service actions.

| op | Additional fields | Outcome |
|---|---|---|
| prepare | worker, index | Stage one submission with the current reservation count. A second stage reports `busy`. |
| commit | worker, index | Require the same staged index and current count, then recheck the checkout gate. `wrong_input` preserves the stage. `stale` discards it. Missing work gives `not_prepared`. |
| crash | worker | Forget that worker's volatile attempt. |
| restart | none | Forget all volatile work. Keep every committed write. |
| receive | ticket | Record the effect once. Unissued or changed tickets yield `no_permit`. A retry yields `duplicate_delivery`. |
| ack | ticket | A matching receipt is required. Outcomes are `acked`, `no_receipt`, or `already_acked`. |

A ticket exactly matches the seven fields `key`, `requestId`, `resource`,
`method`, `operationRef`, `network` and `transaction`. The worker name
identifies a local task, with commits addressing its current staged index.
Neither names nor submission indices serve as global payment identifiers.
The host must associate each command with its current process and principal.

The chronological `timeline` reports state after each event. Only a first
`ready` admission yields a fresh `permit`. Entries in `issued` are retained
forever. The `outbox` holds all issued tickets that have no matching
acknowledgement yet, including operations already applied by the receiver.
The arrays `received` and `acked` are ordered by their own commit times.
The returned `checkpoint.log` includes successful writes only. Every entry
must replay as a change. Invalid documents and unreplayable logs exit 2.

## Proof and test coverage

| Property | Evidence |
|---|---|
| Durable checkout refines serial checkout in commit order. Received and acknowledged lists are exact log projections. | [serializable](../Payments/DurableSafety.lean) |
| Actual grants require a previously unused identifier and business ID, AP2 authorization under both arithmetic profiles, matching settlement and explicit amount. | [Backed.authorized, Sound.unique_grants](../Payments/DurableSafety.lean) |
| No receiver effect precedes a grant. No acknowledgement precedes a receipt. All three identity projections remain duplicate-free. | [restore_sound, Sound.unique_effects](../Payments/DurableSafety.lean) |
| Losing a worker race cannot spend from an old snapshot. Reopening a checkpoint at any prefix and processing a suffix agrees with restarting at that cut. | [race_lost, run_safe, reboot_exact, cut_resume](../Payments/Recovery.lean) |
| A cached checkout cannot emit another permit. Retrying delivery after arbitrary intervening events cannot add another effect. | [permit_once, retry_no_effect, reconcile](../Payments/Recovery.lean) |

`scripts/check.sh` covers kernel replay and the following independent checks.

* [Separate SQLite ledger](../tests/test_durable.py) with unique keys,
  foreign keys and balances derived by aggregation. The narrow synthetic
  profile covers 300 histories, 4,629 steps and every exported log record.
  It checks every one of the example's 13 restart cuts, races two real
  database connections and exits a child immediately before and after SQL
  commit for each of reservation, effect and acknowledgement.
* [Journal host tests](../tests/test_journal.py) exercise separate processes,
  concurrent writers, an invalid batch, corrupted records and a sequence gap.

Install the [pinned SDK dependencies](replay.md) for a second host.

```sh
PYTHON=.venv/bin/python node scripts/compare.mjs examples/durable.json
PYTHON=.venv/bin/python node tests/durable_diff.mjs
```

The [JavaScript scheduler](../tests/durable_driver.mjs) replays 70 histories
with 4,969 events, 363 AP2 checks and 248 simulated x402 settlement calls.
SDKs run on synthetic inputs with a local fetch replacement. Replaying a
checkpoint through this comparison re-evaluates recorded SDK observations.

## Trust boundary

This is an offline model of one authenticated scope, one immutable policy and
a complete, totally ordered history of atomic writes. The host supplies trusted
quote and operation bindings, settlement evidence and receiver receipts.
It must protect the log against edits, omission, forks and rollback. A shorter
valid prefix can replay successfully. Opening usage alone cannot identify
payments before that prefix. Never include real credentials or payment data.

Checkout models a complete verification/settlement script as one reservation
write. That script may finish in an uncertain state, which still consumes
the reservation without issuing a permit. Reconciliation of those payments,
network transmission, signatures, finality, external side effects, recovery
inside a settlement call and eventual delivery are outside the proof. JSON
parsing, local SQLite behavior and the SDK adapters are checked by tests.

The [settlement experiment](settlement.md) checks the window between a
provider debit and a payer receipt in a separate pair of SQLite journals.
