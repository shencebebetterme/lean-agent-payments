from copy import deepcopy
import itertools
import json
from pathlib import Path
import subprocess

example = json.loads(Path("examples/delivered.json").read_text())
pending, timeout, retry, success, deliver = example["events"]


def run(rows, code=0):
    p = subprocess.run([".lake/build/bin/payments"], text=True, capture_output=True,
                       input="".join(json.dumps(j) + "\n" for j in rows))
    assert p.returncode == code, (p.stderr, p.stdout[:400])
    results = list(map(json.loads, p.stdout.splitlines()))
    assert len(rows) == len(results)
    return results


# Independent table for fixed terms. Include unfinished but safe histories.
table = {
    "awaiting": {"P":"pending", "T":"awaiting", "S":"settled"},
    "pending": {"P":"pending", "T":"pending", "R":"used", "S":"settled"},
    "used": {"P":"used", "T":"used", "S":"settled"},
    "settled": {"D":"delivered"}, "delivered": {}
}
ops = dict(zip("PTRSD", example["events"]))
words = [w for n in range(5) for w in itertools.product(ops, repeat=n)] + [tuple("PTRSD")]
rows = [dict(example, events=[ops[k] for k in w]) for w in words]
for w, r in zip(words, run(rows)):
    state = "awaiting"
    for i, op in enumerate(w):
        if op not in table[state]:
            assert not r["valid"] and r["index"] == i, (w, r)
            break
        state = table[state][op]
    else:
        assert r["valid"], (w, r)
    assert r["state"]["phase"] == ("pending" if state == "used" else state)
    assert r["state"]["canRetry"] == (state == "pending")


def change(path, value):
    j = deepcopy(example)
    cur = j
    for key in path[:-1]:
        cur = cur[key]
    cur[path[-1]] = value
    return j


bad = [change(["mandate", key], "49" if key == "cap" else "other")
       for key in example["mandate"]]
bad += [change(["verified"], False), change(["accepted", "terms", "amount"], "51"),
        change(["accepted", "resource"], "other"),
        change(["events", 0, "response", "transaction"], ""),
        change(["events", 0, "response", "network"], "other"),
        change(["events", 3, "response", "transaction"], "other"),
        change(["events", 3, "order", "terms", "payTo"], "other"),
        change(["events", 2, "order", "requestId"], "replay"),
        change(["events", 4, "order", "resource"], "other"),
        change(["events", 4, "transaction"], "other")]
assert all(not r["valid"] for r in run(bad))
run([change(["events", 3, "response", "amount"], "60"),
     change(["order", "terms", "amount"], "050"),
     change(["order", "terms", "extra"], {"a": 1})], 2)
print(f"{len(rows)} histories, {len(bad)} binding violations, 3 malformed inputs passed")

boundary = json.loads(Path("examples/ap2-boundary.json").read_text())
with_context = dict(boundary, policy=dict(boundary["policy"], budgetCents=100))
comparison, accepted, missing = run([boundary, with_context, dict(boundary, usage=None)])
assert comparison == dict(sdk=False, exact=True, differs=True, sdkBudgetCents=28,
                          exactAfter=dict(spent=29, uses=1), sdkAfter=None)
assert accepted["sdkAfter"] == accepted["exactAfter"] == dict(spent=29, uses=1)
assert missing["exactAfter"] is None and missing["sdkAfter"] is None
run([dict(boundary, policy=dict(boundary["policy"], budgetCents=2**53)),
     dict(boundary, policy=dict(boundary["policy"], unknown=1))], 2)

plan = json.loads(Path("examples/x402.json").read_text())
swapped = deepcopy(plan)
swapped["second"]["response"]["transaction"] = "other"
changed = deepcopy(plan)
changed["second"]["response"]["amount"] = "51"
ready, mismatch, price = run([plan, swapped, changed])
assert ready["canDeliver"] and ready["sdk"]["settleCalls"] == 2
assert all(r["sdk"]["success"] and not r["canDeliver"] for r in [mismatch, price])

identifier = json.loads(Path("examples/x402-id.json").read_text())
valid, missing, short, malformed = run([identifier, dict(identifier,extension=None),
    dict(identifier, extension={"info":{"required":False,"id":"short"}},serverRequired=False),
    dict(identifier, extension={"info":{"id":identifier["extension"]["info"]["id"]}})])
assert valid["validated"] == valid["extracted"] == "pay_0123456789ABCDEF" and valid["valid"]
assert missing["valid"] and not missing["requirement"]
assert not short["valid"] and short["requirement"] and short["validated"] is None
assert not malformed["valid"] and malformed["requirement"] and malformed["extracted"]
run([dict(identifier,extension={"info":{"required":True},"schema":{}})],2)
