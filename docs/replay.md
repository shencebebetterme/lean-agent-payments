# Compare a synthetic order with the pinned SDKs

Use the repository root, Lean 4.35.0, Git and Node 24. AP2, checkout and durable histories
also need Python 3.13 and the dependencies pinned in requirements-ap2.txt.

```sh
lake build
npm ci --ignore-scripts
node scripts/compare.mjs examples/x402.json

python3 -m venv .venv
.venv/bin/python -m pip install --only-binary=:all: -r requirements-ap2.txt
PYTHON=.venv/bin/python node scripts/compare.mjs examples/checkout.json
PYTHON=.venv/bin/python node scripts/compare.mjs examples/ap2-boundary.json
PYTHON=.venv/bin/python node scripts/compare.mjs examples/durable.json
```

Copy an example, edit a field or insert a second submission, then pass that
file to the same command. Use only synthetic data. Reports include observed
amounts, transaction references and flags. No credentials are required. The
first AP2 run downloads the pinned Python source. The x402 HTTP adapter
replaces fetch locally. The mock responses come from the input file and
cannot establish settlement finality.

The [command](../scripts/compare.mjs) prints one JSON document with `mode`,
`match`, `lean` and `observed`. The Lean result always includes all of
its fields. The comparison covers the shared projection below.

| Mode | Observed by the independent driver |
| --- | --- |
| [ap2](ap2.md) | The upstream evaluator's decision and the converted cap. Integer policy approval remains a separate Lean result. |
| [x402](x402.md) | Actual SDK method results, exception names, verification count and settlement count. Compare to `lean.sdk`. The host decides whether to deliver. |
| [checkout](checkout.md) | The full output of the independent serial host using both SDKs. Includes every decision, usage, replay cache and delivery permit. |
| [durable](durable.md) | Both SDKs with an independent worker and delivery scheduler. Includes checkpoint replay, every step, tickets, receipts and acknowledgements. |
| sdk | Isolated accepted-term and returned-pending predicates. |
| x402-id | Extension parsing, validation and server requirements. |
| x402-select | Index of the first compatible offer with the declared dynamic keys. |
| x402-percent | Atomic amount observed by the mock settlement function or null for an over-cap override. |

`match` means the compared values agree. In the 29-cent AP2 example,
`match` and `lean.differs` are both true. Lean predicts the SDK's rejection
and separately approves the order using integer cents. In the x402 example,
changing the second transaction can still produce a matching SDK result
while `lean.canDeliver` becomes false. The `trace` mode covers downstream
business records and runs directly with `lake exe payments`.

Use JS-safe integer literals for JSON numbers and canonical unsigned
decimal strings for token amounts and basis points. Use the exact scheme
for the HTTP flow. The server registers the submitted network identifiers
in the local test fixture. Exit codes are 0 for agreement, 1 for a difference
and 2 for unsupported inputs, rejected schemas or adapter errors. The
[CLI regression suite](../tests/compare.mjs) exercises all eight modes.
