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

All visited responses matter. A non-2xx HTTP reply can trigger an SDK
retry even when its body claims success or its amount contradicts the
order. An error claiming success or supplying a different amount invalidates
the ledger evidence. The host reserves the price and returns `review`.
For example, [a first error for 49 units](../examples/checkout-review.json)
and a final success for 50 units leave the SDK result successful but issue
no permit. An identical payment ID then returns the cached review. Another
order using the same network and transaction receives `reused_tx`.

## Evidence

* [Checkout.lean](../Payments/Checkout.lean) proves the admission conditions,
  replay behavior and the exact evidence required for a new permit.
* [CheckoutSafety.lean](../Payments/CheckoutSafety.lean) proves budget and
  use accounting for arbitrary submission histories. Payment IDs, business
  IDs and permitted transaction pairs remain duplicate-free. `permit_sound`
  connects the grant to a matching settlement journal and an admissible
  delivery. `no_second_permit` covers arbitrary interleaving with other orders.
  `permitted_http_error` proves that every visited HTTP error preceding a
  permit reported failure and that its amount, when given, matched the order.
* [CheckoutEvidence.lean](../Payments/CheckoutEvidence.lean) ties normalized
  calls, AP2 context, SDK responses, permits and usage to the submitted history.
  `report_safe` bounds usage after each submission and proves that the grant
  count matches the issued, duplicate-free list of network/transaction pairs.
  Each reported grant is backed by the bound purchase, AP2 approval, visited
  HTTP exchanges and a single settlement supporting the delivery step.
* [The independent host](../tests/checkout_diff.mjs) runs the pinned Python
  AP2 evaluator via a local subprocess and the public TypeScript SDK with
  a fake fetch transport. It checks 68 histories with 356 submissions,
  251 AP2 checks and 246 simulated settlement calls. The Node test also
  checks the payment identifier in serialized requests, reproduces the two
  published recordings byte for byte and verifies their certificates.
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

## Recording and certificate

After the setup above, capture a synthetic request with the actual upstream
libraries, then generate a certificate and verify it again.

```sh
out="$(mktemp -d)"
PYTHON=.venv/bin/python node scripts/observe_checkout.mjs examples/checkout.json > "$out/sdk.json"
python3 scripts/verify_checkout.py --write examples/checkout.json "$out/sdk.json" "$out/Report.lean"
python3 scripts/verify_checkout.py examples/checkout.json "$out/sdk.json" "$out/Report.lean"
```

The last two commands require only the local Lean build and Python's standard
library. The [recorder](../scripts/observe_checkout.mjs) saves the original
request, host decisions and one call record per submission. The latter includes
the AP2 query and observed SDK cap, the actual parsed x402 request bodies and
the scripted transport outcomes. Skipped calls stay absent. Use normalized
fixtures with safe nonnegative JSON integers, canonical decimal strings for
atomic units, empty `extra`, and only the documented reply and identifier fields.
Use nonempty checkout histories. The recorder and proofs contain plaintext.

The [verifier](../scripts/verify_checkout.py) rejects duplicate keys, checks
each original submission against the recording and compares the observed
results to the Lean replay. It rebuilds a [proof](../examples/proofs/checkout.lean)
using the actual recorded values, compares all bytes and runs Lean only on
its fresh copy. SHA-256 digests of both input files are checked outside Lean.
Appending even a newline invalidates an old certificate. `--write` creates a
new file after verification. Both observation and certificate disagreements
exit 1. Malformed input and tool failures exit 2. A valid certificate can
also describe a denied or [withheld permit](../examples/proofs/checkout-review.lean).

The kernel checks typed values, visited exchanges and running totals.
The raw JSON projection, transport capture, SDK identity and authenticity
of the supplied records remain trusted. The HTTP responses come from a
local fixture. A matching recording alone cannot establish finality.

Proofs assume sequential, durable and atomic reservation updates, truthful
external SDK observations and caller-supplied identity bindings. They do not
establish finality, signature verification, at-most-once network effects
under a crash, or a liveness guarantee.
