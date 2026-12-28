# AP2 constraint audit

```sh
lake build
lake exe payments examples/ap2-boundary.json
python3 -m venv .venv
.venv/bin/python -m pip install --only-binary=:all: -r requirements-ap2.txt
.venv/bin/python tests/ap2_diff.py
```

Use Python 3.13 and Git. The first comparison fetches Google AP2 commit
`e1ea56db72a6385bce3e5c1112b3a56ce60acb43` into ignored `.ap2-src/`.
[The driver](../tests/ap2_diff.py) loads the upstream Python modules
from that commit, builds real Pydantic OpenPaymentMandate and PaymentMandate
objects, then calls [check_payment_constraints](https://github.com/google-agentic-commerce/AP2/blob/e1ea56db72a6385bce3e5c1112b3a56ce60acb43/code/sdk/python/ap2/sdk/constraints.py#L489-L541).
It does not require keys or actual payment credentials.

## A reproducible one-cent difference

The [SDK budget evaluator](https://github.com/google-agentic-commerce/AP2/blob/e1ea56db72a6385bce3e5c1112b3a56ce60acb43/code/sdk/python/ap2/sdk/constraints.py#L278-L313)
converts the floating-point budget to cents with `int(max * 100)`.
For USD 0.29 the product is about 28.999999999999996 and truncates to 28.
With no prior spend, a 29-cent request fits the integer limit but fails the
SDK check. [The example](../examples/ap2-boundary.json) preserves both answers.

| Output | Meaning |
| --- | --- |
| exact, sdk | Independent decisions on the same prior usage |
| sdkBudgetCents | Predicted cap after the two floating-point roundings |
| exactAfter, sdkAfter | Proposed host counters for a successful approval, null on rejection |
| differs | Decisions differ for this payment |

The exhaustive grid for 0 through 10,000 cents sets the payment equal to
the limit, with no prior spend. 573 of these 10,001 boundary cases lose
one cent in conversion. This is a constructed boundary test. The wider
suite also includes changed merchant IDs, website fallback, missing usage,
wrong currencies, instrument and reference mismatches, repeated use and
large budgets. It checks agreement with the SDK even where exact cents differ.

## How far apart can the two caps be?

For integer cent budgets below 2^53,
[budget_window](../Payments/Budget.lean) proves that the integer simulation
of the two binary64 rounding steps followed by truncation differs from the
input by **at most one cent**. The first rounding changes the scaled
amount by at most 50 units, with at least 64 units per cent. The second
rounding uses a grid whose step divides a cent. Below 100 × 2^46 cents
the simulation cannot raise the cap.

`exact_only_boundary` proves that an approval confined to the integer policy
can occur only if cumulative spend equals the cap and the conversion loses
one cent. In the opposite direction, `sdk_only_boundary` requires cumulative
spend to exceed the cap by exactly one cent, with the conversion increasing
it by the same amount. Both results assume the other constraints agree.

Run `lake exe payments examples/ap2-upward.json` to see the upper case.
The synthetic budget and the prior spend are both 7,036,874,417,766,401
cents. The pinned SDK converts that cap to 7,036,874,417,766,402 and accepts
one cent more. The exact policy rejects the request. The large magnitudes
are chosen for numeric coverage. [Checkout](checkout.md) requires both
decisions before settlement. `conservative_iff` and `gate_budget` show how
that check enforces the smaller cap on every new reservation.

The differential suite checks **22,430** decisions and conversions, including
neighborhoods of every relevant power of two in dollars and cents. The
simulated and Python decisions agree on all cases. The integer policy
differs on 1,077 of these deliberately selected rows. Twelve distinct
budgets give an SDK-only approval. The proof covers the arithmetic model.
The correspondence with CPython and Pydantic is established by these tests.

## Scope

Mode `ap2` accepts the explicit projection shown in the example. Use nonnegative
integer cents, a USD policy with budget below 2^53 cents, two-sided amount
range, payee and instrument lists, ON_DEMAND occurrence cap and an open
checkout reference. A missing usage context is represented by null and
fails closed. When both merchant IDs are nonempty the SDK compares IDs.
Otherwise the name and website must match and both must be nonempty.
The payment reference compares the supplied open checkout hash with the
constraint. The caller must establish its provenance.

[AP2.lean](../Payments/AP2.lean) proves equivalence of the Boolean checker
to the conjunctive rule, cumulative use and spend for sequential approvals,
a rounding bound, the 29-cent example and a criterion for exact-only
acceptance. `sdkCents` uses integer quotients and ties-to-even to simulate
binary64 conversion and multiplication. The comparison to CPython and
Pydantic is empirical. [AP2 payment constraints](https://ap2-protocol.org/ap2/payment_mandate/)
cover additional variants. No other currencies, time-based recurrence,
JWT verification, disclosure, preset claims or persistence are modeled.
USD cents and token atomic units belong to separate profiles. Never infer
a conversion between them.
