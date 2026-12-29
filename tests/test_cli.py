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

upward = json.loads(Path("examples/ap2-upward.json").read_text())
up, = run([upward])
assert up == dict(sdk=True, exact=False, differs=True, sdkBudgetCents=7036874417766402,
                  exactAfter=None, sdkAfter=dict(spent=7036874417766402,uses=1))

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

checkout = json.loads(Path("examples/checkout.json").read_text())
item, = checkout["submissions"]
conflict = deepcopy(item)
conflict["operationRef"] = "new-body"
different_id = deepcopy(item)
different_id["extension"]["info"]["id"] += "B"
second = deepcopy(different_id)
second["order"]["requestId"] = second["accepted"]["requestId"] = "job-10"
second["quote"]["mandate"]["requestId"] = "job-10"
ledger, = run([dict(checkout,submissions=[item,item,conflict,different_id,second])])
assert ledger["usage"] == {"spent":58,"uses":2}
assert ledger["permits"] == 1 and ledger["reservations"] == 2
assert [d["status"] for d in ledger["decisions"]] == [
    "ready","cached","conflict","duplicate_request","reused_tx"]
assert ledger["decisions"][1]["cachedStatus"] == "ready"
assert all(d["permit"] is None for d in ledger["decisions"][1:])
assert all(d["sdk"] is None for d in ledger["decisions"][1:4])
timed = dict(item,second={"kind":"timeout"})
unknown = dict(item,first={"kind":"timeout"})
for row, status in [(timed,"pending"),(unknown,"awaiting")]:
    log, = run([dict(checkout,submissions=[row,item])])
    assert log["reservations"] == 1 and log["permits"] == 0
    assert log["decisions"][1]["cachedStatus"] == status
    assert log["decisions"][1]["sdk"] is None
overlap = dict(checkout,policy=dict(checkout["policy"],budgetCents=29))
assert run([overlap])[0]["decisions"][0]["status"] == "sdk_denied"
up_item = deepcopy(item)
up_item["payment"]["amount"] = up_item["quote"]["cents"] = 1
full = dict(checkout,usage=upward["usage"],policy=upward["policy"],submissions=[up_item])
halt, = run([full])
assert halt["decisions"][0]["status"] == "exact_denied"
assert halt["decisions"][0]["sdk"] is None and halt["usage"] == upward["usage"]
assert halt["permits"] == halt["reservations"] == 0
for fields in [{"success": True}, {"amount": "49"}, {"success": True, "amount": "49"}]:
    suspect = deepcopy(item)
    suspect["first"]["response"].update(fields)
    trial, = run([dict(checkout, submissions=[suspect, item])])
    first, replayed = trial["decisions"]
    assert first["sdk"]["success"] and first["sdk"]["settleCalls"] == 2
    assert first["status"] == replayed["cachedStatus"] == "review"
    assert trial["reservations"] == 1 and trial["permits"] == 0
    assert trial["usage"] == {"spent": 29, "uses": 1}
matched = deepcopy(item)
matched["first"]["response"]["amount"] = "50"
assert run([dict(checkout, submissions=[matched])])[0]["permits"] == 1
run([dict(checkout,usage=None),dict(checkout,usage={"spent":101,"uses":0}),
     dict(checkout,submissions=[dict(item,unknown=True)])],2)
print("Checkout reservations, SDK rounding gate, replay and transaction reuse passed")
