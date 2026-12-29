# From an AP2 approval to a single x402 delivery permit

```sh
lake exe payments examples/checkout.json
```

The [example](../examples/checkout.json) supplies a trusted checkout quote
for 29 USD cents payable as 50 atomic units of token-A. A facilitator reports
a pending transaction and then confirms the same transaction with the exact
amount. Two settlement calls consume one reservation and yield one permit.
The permit identifies the business request, network and transaction. It
authorizes the next ledger action. The checker never sends money or invokes
a service.

For worker conflicts, checkpoint recovery and acknowledged delivery, see
the [durable extension](durable.md).

## Input boundary

One JSON document covers one authenticated principal and one policy. Supply
`usage` from before the log and replay the complete ordered `submissions`
for this scope. Each document starts with an empty identifier store.
Earlier usage counts against the limits. Its historical keys are unavailable,
so it cannot prevent replays of submissions omitted from this document.

Each submission uses the [AP2 payment projection](ap2.md), a normalized
[payment-identifier extension](x402.md#payment-identifier), the [x402
response plan](x402.md) and the following application data.

| Field | Meaning |
| --- | --- |
| quote.mandate | Trusted order ID, resource, recipient, network, asset and atomic-unit cap. |
| quote.merchantId, instrument, checkoutHash | Expected AP2 merchant ID, payment instrument and open checkout reference. The combined profile requires a nonempty merchant ID. |
| quote.cents, atomic | Explicit positive price pair. Cents are an integer. Atomic units are a canonical decimal string. The checker infers no exchange rate. |
| quote.method, operationRef | Expected GET/POST method and a host-provided reference to the normalized operation, including its relevant parameters. |
| method, operationRef, order, accepted | The requested operation and the accepted x402 terms. These must exactly match the trusted projections. |

Verify quote provenance, identity, instrument ownership and operation references
outside Lean. The quote and the mandate are trusted inputs. Allowing an
untrusted buyer to choose them would invalidate these assumptions.

## Decisions

An identifier binds the complete normalized purchase. The binding excludes
facilitator observations. The server serializes lookups and reservations.
The simulator evaluates the two AP2 budget calculations conservatively before
the x402 verification and settlement steps.

| Status | Recorded effect |
| --- | --- |
| invalid_identifier, unbound, exact_denied, sdk_denied | No reservation, SDK settlement or delivery. |
| verification_failed | One verification, no settlement. |
| cached | Same normalized purchase under an existing ID. The previous status is returned with no new calls, reservation or permit. |
| conflict, duplicate_request | Same ID with different purchase, or the same business request with a different key. No new calls. |
| ready | A fresh exact settlement with explicit amount evidence. One new permit. |
| awaiting, pending | An uncertain result, including a timeout. Preserve the reservation. |
| review, reused_tx | Contradictory or missing settlement evidence, or a previously seen (network, transaction) pair. Preserve the reservation and withhold delivery. |

Once settlement is attempted, both amount and use are reserved even for
a failure or timeout. All observed nonempty transaction references are
remembered. An earlier pending observation also blocks reuse for a separate
purchase. A retry within the SDK is part of the original submission.
A new submission with the same identifier cannot restart that settlement.
Pending records require external reconciliation. The single-order `trace`
mode can check later reports against the recorded transaction. This replay
profile does not release reserved budgets or implement persistence.

## Evidence

* [Checkout.lean](../Payments/Checkout.lean) proves the admission conditions,
  replay behavior and the exact evidence required for a new permit.
* [CheckoutSafety.lean](../Payments/CheckoutSafety.lean) proves budget and
  use accounting for arbitrary submission histories. Payment IDs, business
  IDs and permitted transaction pairs remain duplicate-free. `permit_sound`
  connects the grant to a matching settlement journal and an admissible
  delivery. `no_second_permit` covers arbitrary interleaving with other orders.
* [The independent host](../tests/checkout_diff.mjs) runs the pinned Python
  AP2 evaluator via a local subprocess and the public TypeScript SDK with
  a fake fetch transport. It checks 63 histories with 345 submissions,
  245 AP2 checks and 234 simulated settlement calls. The Node test also
  checks the payment identifier is present in the serialized requests.
  The cross-protocol policy is implemented by this host. The two upstream
  libraries implement only their respective protocol operations.

To reproduce with Git, Python 3.13, Node 24 and npm, run from the repository root.

```sh
lake build
npm ci --ignore-scripts
python3 -m venv .venv
.venv/bin/python -m pip install --only-binary=:all: -r requirements-ap2.txt
PYTHON=.venv/bin/python node tests/checkout_diff.mjs
```

Proofs assume sequential, durable and atomic reservation updates, truthful
external SDK observations and caller-supplied identity bindings. They do not
establish finality, signature verification, at-most-once network effects
under a crash, or a liveness guarantee.
