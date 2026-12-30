# Lean Agent Payments

Replay AP2 authorizations, x402 settlement and retries to reconcile a payer’s budget with the provider’s ledger.

[中文说明](README.zh-CN.md) · [SQLite experiment](docs/settlement.md) · [Replay a proof](https://github.com/shencebebetterme/LeanFactory/blob/main/PROJECTS.md#lean-agent-payments) · [LeanFactory](https://github.com/shencebebetterme/LeanFactory)

> **The payer reserved 74 cents against a 100-cent cap. The provider recorded 103 cents in charges.**

Can a worker safely retry after a settlement timeout? In this [local SQLite experiment](scripts/capture_settlement.py), the worker exits after a debit commits but before the payer gets the receipt. Two databases track synthetic purchases without moving funds.

## A lost settlement reply costs 29 extra cents

With [Lean 4.35.0](lean-toolchain), Lake and Python 3.10+ installed, run these commands from the repository root. All three replays work offline with the Python standard library.

```sh
lake build
python3 -S scripts/verify_settlement.py examples/settlement-retry.json \
  --verify examples/proofs/settlement-retry.lean
python3 -S scripts/verify_settlement.py examples/settlement-pending.json \
  --verify examples/proofs/settlement-pending.lean

# Counterexample, expected exit 1
python3 -S scripts/verify_settlement.py examples/settlement-duplicate.json \
  --verify examples/proofs/settlement-duplicate.lean
```

| Recording and proof | Reserved `spent` | Debited `chargedCents` | Receipts | Exit |
| --- | ---: | ---: | ---: | ---: |
| [Recovered](examples/settlement-retry.json) · [proof](examples/proofs/settlement-retry.lean) | 74 | 74 | 2 | 0 |
| [Still pending](examples/settlement-pending.json) · [proof](examples/proofs/settlement-pending.lean) | 74 | 29 | 1 | 0 |
| [Split commit](examples/settlement-duplicate.json) · [refusal](examples/proofs/settlement-duplicate.lean) | 74 | 103 | 1 | 1 |

The [verifier](scripts/verify_settlement.py) reports the final snapshot on success and the first failing snapshot on rejection. The first six snapshots of the recovered and split runs are identical. The last command reports `duplicate_charge` at zero-based index 6. Inspect `frames[6].observed.charges`. After the 45-cent order settled, transactions 2 and 3 each charged 29 cents under the same idempotency key.

```mermaid
sequenceDiagram
    participant W as Worker
    participant P as Provider
    W->>P: Debit 29 cents for order A
    P->>P: Commit transaction 2
    Note over W,P: Worker exits before saving the receipt
    W->>P: Retry with the same key
    alt Debit and key committed together
        P-->>W: Reuse transaction 2
    else Key still missing
        P->>P: Charge 29 cents again
        P-->>W: Return transaction 3
    end
```

Look up the original key before retrying. The provider should commit the debit and its lookup entry in one transaction. A crash between separate commits can hide an existing charge from the retrying worker.

The pending case exits 0 with 45 cents still uncharged. The last command exits 1 after verifying the refusal proof. Exit 2 signals an input, certificate or tool error.

The [model](Payments/Settlement.lean) assumes complete, truthful, serial observations for one payer. The [safety proof](Payments/SettlementSafety.lean) accounts for charges against reservations at every snapshot and limits each key and order to one charge. For the fault recording, `uncovered` proves a safety violation and `overBudget` proves the cap was exceeded. The proof gives no guarantee of eventual completion.

## Run a payment replay

Check AP2 authorizations, x402 settlement and resource delivery against recorded events. The offline Lean 4 checker tracks single orders and shared checkout budgets, including retries and pending payments. It never signs or sends a payment.

Use Elan for Lean 4.35.0 and install Python 3.10+.

```sh
lake build
lake exe payments examples/delivered.json
lake exe payments examples/premature.json
scripts/check.sh
```

To compare against the SDK, use Node 22+ and npm.

```sh
npm ci --ignore-scripts
node tests/sdk_diff.mjs
```

With no file, `.lake/build/bin/payments` reads JSON lines.
A normal verdict exits 0. Check `valid` and `state.phase` separately.
The first example reaches `delivered`. The second attempts delivery before settlement and fails at event 1 with `valid` set to `false`.
A valid trace may still be awaiting confirmation. Invalid transitions
report a zero-based event index and the preceding state. Parse errors exit 2.

## When a receiver commits just before restart

Run `lake exe payments examples/durable.json`. Two workers prepare the same
checkout. One reserves 29 cents and the other loses its snapshot. A restart,
a cached submission, a lost acknowledgement and a redelivery leave exactly
one reservation and one receiver effect. The [recovery guide](docs/durable.md)
includes a local SQLite journal, checkpoint replay, [Lean proofs](Payments/Recovery.lean)
and tests that terminate a worker on each side of three SQL commits.
Everything uses offline synthetic data.

## Combined checkout

Run `lake exe payments examples/checkout.json`. The [checkout model](docs/checkout.md)
binds a trusted AP2 price to an exact x402 payment, reserves budget through
uncertain outcomes, and tracks payment and business IDs across orders.
A fresh permit requires explicit settlement amount evidence. The combined
differential test uses both upstream SDKs in the same run.

### Verify a checkout recording

A pending HTTP error reports 49 units. The retry reports success for the
quoted 50 units. The [review case](examples/checkout-review.json) keeps
the reservation and withholds the permit. Replaying the purchase hits the
cache. Using the same transaction for another purchase also yields no permit.
The resulting [SDK recording](examples/checkout-review.sdk.json) has two
reservations, 58 cents in use and zero permits.

With the build complete, verify both reports offline using Python 3.10+.

```sh
python3 scripts/verify_checkout.py examples/checkout.json examples/checkout.sdk.json examples/proofs/checkout.lean
python3 scripts/verify_checkout.py examples/checkout-review.json examples/checkout-review.sdk.json examples/proofs/checkout-review.lean
python3 scripts/verify_checkout.py examples/checkout.json examples/checkout-invalid.sdk.json examples/proofs/checkout.lean
```

The third command exits 1 at `observed.decisions[0].permit.transaction`.
Add `--write` with a new output path to create a checked certificate.
Exit 0 means the report agrees, including denials. Inspect `permits`
separately. Input or tool errors exit 2.
[Replay instructions](docs/checkout.md#recording-and-certificate) cover
the pinned AP2 evaluator, x402 SDK, local HTTP transport and the bytes
bound by the certificate. No wallet, credentials or live funds are involved.

## Trace contract

[delivered.json](examples/delivered.json) shows the normalized records.
One trace has one immutable order. Bind its requestId and resource to the
trusted mandate, compare the merchant address, network and asset, and check
the amount against the remaining cap. Amounts and cap are canonical unsigned
decimal strings in the same atomic unit. The accepted order must match the
offer exactly and the external verification result must be true.

| Current phase | Input | New phase |
| --- | --- | --- |
| awaiting | timeout | awaiting |
| awaiting | report settlement_pending with nonempty transaction and matching network | pending |
| pending | timeout or same pending report | pending, retry budget unchanged |
| pending | retry same order and transaction once | pending, retry spent |
| awaiting or pending | successful report with a transaction matching any pending hash | settled |
| settled | deliver same order and transaction | delivered |

All other transitions fail closed. A timeout without a known transaction
permits waiting for a report only. Retry means reconciliation using the
same payload and a durable pending store. Other errors, cancellation,
refunds, alternate transactions and service execution before payment are
outside this profile. A report carries the host's independently resolved
order. If the response also has an amount, the adapter checks it against
that order.

## Proofs and implementation checks

* [Model.lean](Payments/Model.lean) uses an application-specific projection
  of [AP2 checkout](https://ap2-protocol.org/ap2/checkout_mandate/) and
  [payment](https://ap2-protocol.org/ap2/payment_mandate/) constraints.
  The host verifies credentials, computes remaining allowance, associates
  merchants with addresses and resolves the resource. No AP2 token parsing
  or signature validation is implemented.
* [Ledger.lean](Payments/Ledger.lean) extracts settlement and delivery lists
  from events. The induction in `trace_records` connects both lists to the
  final phase. `settlement_authorized`, `at_most_once` and
  `delivery_consistent` bound successful records and force any delivery
  to match the settled order and transaction. `pinned_transaction`,
  `timeout_preserves` and `retry_limit` cover reconciliation.
* [x402 v2 §9](https://github.com/x402-foundation/x402/blob/ea17e7561b269fe590ab5f2e0aa3c72274655219/specs/x402-specification-v2.md)
  defines the pending response. [SDK comparison](tests/sdk_diff.mjs) uses
  [@x402/core 2.35.0](https://www.npmjs.com/package/@x402/core/v/2.35.0)
  with a local stub facilitator. Mode `sdk` takes required and accepted
  terms plus response and compares two independent decisions. The test
  invokes findMatchingRequirements and the compiled settleWithPendingRetry
  method on 192 combinations. Scope is empty extra, normalized terms,
  returned responses and no dynamic fields. The SDK retry predicate alone
  does not enforce a network match. The ledger additionally requires it.
* [CLI tests](tests/test_cli.py) compare 782 histories with a separate
  transition table and mutate bindings, amounts and verification flags.

The guarantees are per accepted history, including unfinished prefixes.
To apply them across processes the host must serialize and persist a single
history per business key, authenticate records, ensure idempotent external
effects and supply trustworthy settlement finality and fulfillment evidence.
Independent replays, actual transfers, availability and eventual delivery
are outside these proofs. The CLI is a projection checker, not a wire schema
validator. Use fresh synthetic data, never payment secrets.

## Replay one input with the SDKs

Run `node scripts/compare.mjs examples/x402.json` after building and installing
the Node dependencies. The [comparison guide](docs/replay.md) covers all
eight SDK projections and the Python setup for AP2 and checkout. A matching
SDK output and permission to deliver are independent results.

## AP2 Python SDK comparison

Run `lake exe payments examples/ap2-boundary.json` to see a 29-cent
approval that changes when the pinned SDK converts the budget via
floating point. [Reproduce with the upstream Python SDK](docs/ap2.md).
[Budget.lean](Payments/Budget.lean) bounds the simulated discrepancy by
one cent for the full input range. `examples/ap2-upward.json` demonstrates
the opposite rounding direction at a large synthetic limit.
The AP2 profile evaluates payee, amount, budget, instrument, recurrence count
and supplied open checkout reference. It keeps USD cents separate from
the token units used by the x402 ledger.

## x402 SDK and delivery

[Reproduce the public SDK audit](docs/x402.md). The `x402` mode retains
both settlement attempts and reports SDK outcome and delivery eligibility
separately. `x402-select` checks ordered offers with nested extra fields.
`x402-percent` checks the integer amount sent for a percentage override.
The earlier `sdk` mode remains available for isolated predicates.

[Payment identifiers](docs/x402.md#payment-identifier) are checked independently
from the server requirement. Try `lake exe payments examples/x402-id.json`
or run `node tests/id_diff.mjs` after `npm ci --ignore-scripts`.

## Proof checks

`scripts/check.sh` runs [the dependency audit](tests/Audit.lean) and replays
the library and CLI modules with `leanchecker`. The audit checks every
imported project theorem, including private and generated lemmas. It
rejects additional axiom declarations and dependencies outside `propext`,
`Classical.choice` and `Quot.sound`.
