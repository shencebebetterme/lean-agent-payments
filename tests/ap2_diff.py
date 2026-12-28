"""Replay the upstream Python evaluator on synthetic, schema-validated mandates."""
from copy import deepcopy
import io
import json
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

REV = "e1ea56db72a6385bce3e5c1112b3a56ce60acb43"
REPO = "https://github.com/google-agentic-commerce/AP2.git"
ROOT = "code/sdk/python"
CACHE = ".ap2-src"
GIT = ["git", "--git-dir=" + CACHE]
EXAMPLE = json.loads(Path("examples/ap2-boundary.json").read_text())


def load_sdk(directory):
    if not Path(CACHE).exists():
        subprocess.run(GIT + ["init", "-q", "--bare"], check=True)
    if subprocess.run(GIT + ["cat-file", "-e", REV + "^{commit}"],
                      stderr=subprocess.DEVNULL).returncode:
        subprocess.run(GIT + ["fetch", "-q", "--depth=1", "--no-tags", REPO, REV], check=True)
        subprocess.run(GIT + ["update-ref", "refs/pins/" + REV, REV], check=True)
    data = subprocess.check_output(GIT + ["archive", REV, ROOT + "/ap2/sdk"])
    with tarfile.open(fileobj=io.BytesIO(data)) as archive:
        archive.extractall(directory, filter="data")
    sys.path.insert(0, str(Path(directory) / ROOT))
    from ap2.sdk import constraints
    assert Path(constraints.__file__).resolve().is_relative_to(Path(directory).resolve())
    return constraints


def evaluate(sdk, row):
    m, u, p = row["policy"], row["usage"], row["payment"]
    instrument = lambda value: dict(id=value, type="fixture")
    # Converting from decimal text exercises the same float input as a JSON number.
    raw_budget = f'{m["budgetCents"] // 100}.{m["budgetCents"] % 100:02}'
    budget = sdk.Budget(currency=m["currency"], max=float(raw_budget))
    policy = sdk.OpenPaymentMandate(cnf={}, constraints=[
        sdk.AmountRange(currency=m["currency"], min=m["minimum"], max=m["maximum"]),
        sdk.AllowedPayees(allowed=m["allowedPayees"]),
        sdk.AllowedPaymentInstruments(allowed=list(map(instrument, m["allowedInstruments"]))),
        sdk.PaymentReference(conditional_transaction_id=m["reference"]),
        sdk.AgentRecurrence(frequency="ON_DEMAND", max_occurrences=m["maxUses"]),
        budget,
    ])
    payment = sdk.PaymentMandate(
        transaction_id="synthetic-closed-checkout", payee=p["payee"],
        payment_amount=dict(currency=p["currency"], amount=p["amount"]),
        payment_instrument=instrument(p["instrument"]))
    context = sdk.MandateContext(total_amount=u["spent"], total_uses=u["uses"]) if u else None
    violations = sdk.check_payment_constraints(
        policy, payment, open_checkout_hash=p["openCheckoutHash"], mandate_context=context)
    return not violations, int(budget.max * 100)


def cases():
    yield EXAMPLE
    yield json.loads(Path("examples/ap2-upward.json").read_text())
    base = deepcopy(EXAMPLE)
    base["policy"]["budgetCents"] = 100
    yield base
    yield {**base, "usage": None}
    for key, values in [
        ("currency", ["USD", "EUR"]), ("amount", [0, 1, 49, 50, 51]),
        ("openCheckoutHash", ["", "checkout-1", "checkout-2"]),
        ("instrument", ["other", "synthetic-1"])
    ]:
        for value in values:
            yield {**base, "payment": {**base["payment"], key: value}}
    for uses in [0, 1, 2, 3]:
        for spent in [70, 71, 72, 100]:
            yield {**base, "usage": dict(uses=uses, spent=spent)}
    for candidate in ["", "m-17", "other"]:
        for target in ["", "m-17", "third"]:
            for website in ["", "https://example.org", "https://example.net"]:
                for name in ["", "Data Lab", "Lab"]:
                    row = deepcopy(base)
                    row["policy"]["allowedPayees"][0]["id"] = candidate
                    row["payment"]["payee"] = dict(id=target, website=website, name=name)
                    yield row
    for key in ["allowedPayees", "allowedInstruments"]:
        yield {**base, "policy": {**base["policy"], key: []}}
    for cents in [*range(10_001),
                  *(2**i + j for i in range(14, 53) for j in [-1, 0, 1]), 2**53-1]:
        yield {**base, "policy": {**base["policy"], "budgetCents": cents,
                                  "minimum": 0, "maximum": 2**53-1},
               "payment": {**base["payment"], "amount": cents}}

    # Check each transition of the binary64 exponent in dollars and cents,
    # including the first exponent that permits a +1 error.
    anchors = {100*2**i for i in range(47)} | {2**i for i in range(54)}
    for cents in sorted({n+j for n in anchors for j in range(-32,33) if 0 < n+j < 2**53}):
        for spent in [cents-1,cents]:
            yield {**base, "policy": {**base["policy"], "budgetCents": cents},
                   "usage": dict(uses=0, spent=spent),
                   "payment": {**base["payment"], "amount": 1}}


def compare(sdk):
    rows = list(cases())
    result = subprocess.check_output([".lake/build/bin/payments"], text=True,
                                     input="".join(json.dumps(row) + "\n" for row in rows))
    divergences = 0
    lower = set()
    higher = set()
    for index, (raw, row) in enumerate(zip(result.splitlines(), rows, strict=True)):
        actual = evaluate(sdk, row)
        model = json.loads(raw)
        assert (model["sdk"], model["sdkBudgetCents"]) == actual, (row, model, actual)
        if index == 0:
            assert model["exact"] and not actual[0] and actual[1] == 28
        cents = row["policy"]["budgetCents"]
        assert abs(actual[1]-cents) <= 1
        if cents < 100*2**46:
            assert actual[1] <= cents
        if model["sdk"] and not model["exact"]:
            higher.add(cents)
            assert cents >= 100*2**46
            assert row["usage"]["spent"] + row["payment"]["amount"] == cents+1 == actual[1]
        if model["differs"]:
            divergences += 1
            if cents <= 10_000:
                assert model["sdkBudgetCents"] + 1 == cents
                lower.add(cents)
            assert model["sdkBudgetCents"] != row["policy"]["budgetCents"]
    assert len(lower) == 573
    assert min(higher) == 100*2**46+1
    print(f"AP2 {REV[:10]} matched {len(rows)} decisions and budget conversions; "
          f"{divergences} decision differences from integer cents, {len(higher)} distinct higher caps")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        compare(load_sdk(directory))
