"""Cross-check Lean with independent SQLite commits, abrupt exits and both retry policies."""
from copy import deepcopy
from itertools import product
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path("scripts").resolve()))
import capture_settlement as runtime
from verify_checkout import simulate


def expected(doc):
    frames = doc["frames"]
    after = frames[-1]["observed"]
    return dict(valid=True, attempts=len(frames), crashes=sum(f["exitCode"] >= 70 for f in frames),
                denied=sum(f["exitCode"] == 10 for f in frames),
                reservations=len(after["holds"]), spent=after["usage"]["spent"],
                charges=len(after["charges"]), chargedCents=sum(c["bill"]["cents"] for c in after["charges"]),
                acknowledgements=len(after["acknowledgements"]))


def reproduce():
    with TemporaryDirectory(prefix="settlement-capture-") as scratch:
        folder = Path(scratch) / "fresh"
        result = subprocess.run([sys.executable, "-B", "-S", "scripts/capture_settlement.py",
                                 "--out", folder], text=True, capture_output=True, check=True, timeout=60)
        summary = json.loads(result.stdout)
        for name in ("retry", "pending", "duplicate"):
            file = f"settlement-{name}.json"
            assert (folder / file).read_bytes() == (Path("examples") / file).read_bytes()
        assert summary["exitCodes"]["settlement-retry.json"] == [70, 71, 72, 10, 0, 73, 74, 75, 0]
        # Refuse accidental replacement of a previous observation directory.
        again = subprocess.run(result.args, text=True, capture_output=True, timeout=10)
        assert again.returncode == 2 and "error" in json.loads(again.stderr)
    good = json.loads(Path("examples/settlement-retry.json").read_bytes())
    bad = json.loads(Path("examples/settlement-duplicate.json").read_bytes())
    # Both runs have the same opportunities to fail. Until the next attempt,
    # the committed debit without a dedup row looks like a normal lost reply.
    assert good["frames"][:6] == bad["frames"][:6]
    assert good["requests"] == bad["requests"]
    for x, y in zip(good["frames"], bad["frames"], strict=True):
        assert (x["request"], x["exitCode"]) == (y["request"], y["exitCode"])
    bad_cut = bad["frames"][6]["observed"]
    assert [row["tx"] for row in bad_cut["charges"]] == [3, 2, 1]
    assert bad_cut["charges"][0]["bill"] == bad_cut["charges"][1]["bill"]
    assert len(bad_cut["acknowledgements"]) == 1
    assert bad_cut["usage"] == {"spent": 74, "uses": 2}
    assert sum(c["bill"]["cents"] for c in bad_cut["charges"]) == 103
    assert good["policy"]["budgetCents"] == 100
    return good


def pairs():
    # Every ordered pair of interruption sites and normal returns, then one
    # clean retry. The provider must have exactly one durable debit at the end.
    stops = [None, 70, 71, 72, 73, 74, 75]
    scenario = runtime.demonstration()
    runs = []
    for a, b in product(stops, repeat=2):
        good = runtime.capture(scenario, [(0, a), (0, b), (0, None)])
        assert good["frames"][0]["exitCode"] == (a or 0)
        last = good["frames"][-1]["observed"]
        assert len(last["holds"]) == len(last["charges"]) == len(last["acknowledgements"]) == 1
        assert last["charges"] == last["acknowledgements"]
        assert last["usage"] == {"spent": 29, "uses": 1}
        runs.append(good)
    assert simulate(runs) == list(map(expected, runs))

    # After the provider has committed a debit in isolation, the next
    # completed provider commit charges again. Earlier exits only postpone it.
    faults = [runtime.capture(scenario, [(0, 73), (0, b), (0, None)], split=True) for b in stops]
    for cut, report in zip(stops, simulate(faults), strict=True):
        assert not report["valid"] and report["error"] == "duplicate_charge"
        assert report["index"] == (2 if cut in (70, 71, 72) else 1)
        assert (report["charges"], report["chargedCents"], report["spent"]) == (2, 58, 29)
    return len(runs), len(faults)


def gates():
    runs = []
    # The cents cap is converted through the same binary64 operations used by
    # the SDK at this boundary, independently of Lean's rational reconstruction.
    small = runtime.demonstration()
    small["policy"]["budgetCents"] = 29
    runs.append(runtime.capture(small, [(0, None)]))
    assert runs[-1]["frames"][0]["exitCode"] == 10

    previous = runtime.demonstration()
    previous["usage"].update(spent=71, uses=3)
    runs.append(runtime.capture(previous, [(0, 73), (1, None), (0, None)]))
    assert [f["exitCode"] for f in runs[-1]["frames"]] == [73, 10, 0]
    assert runs[-1]["frames"][-1]["observed"]["usage"] == {"spent": 100, "uses": 4}

    limit = runtime.demonstration()
    limit["policy"]["maxUses"] = 1
    runs.append(runtime.capture(limit, [(0, 71), (1, None), (0, None)]))
    assert [f["exitCode"] for f in runs[-1]["frames"]] == [71, 10, 0]

    # Conflict on a held payment, reuse of a business key with a different
    # ID, malformed identifier, denied preflight, unbound quote, wrong terms.
    blocked = runtime.demonstration()
    a, b, _ = blocked["requests"]
    conflict, alias, invalid, denied, unbound, terms = map(deepcopy, [a, a, b, b, b, b])
    conflict["operationRef"] = conflict["quote"]["operationRef"] = "another-operation"
    alias["extension"]["info"]["id"] = "pay_another_worker"
    invalid["extension"]["info"]["id"] = "short"
    denied["verify"] = "denied"
    unbound["quote"]["atomic"] = "89"
    terms["accepted"]["terms"]["network"] = "eip155:1"
    blocked["requests"].extend([conflict, alias, invalid, denied, unbound, terms])
    history = [(0, 73)] + [(index, None) for index in range(3, 9)] + [(0, None)]
    runs.append(runtime.capture(blocked, history))
    frames = runs[-1]["frames"]
    assert [f["exitCode"] for f in frames] == [73] + [10] * 6 + [0]
    assert all(f["observed"] == frames[0]["observed"] for f in frames[1:-1])
    assert simulate(runs) == list(map(expected, runs))
    return len(runs)


def leaves(value):
    if isinstance(value, dict):
        for key, child in value.items():
            for tail in leaves(child):
                yield (key, *tail)
    elif isinstance(value, list):
        for index, child in enumerate(value):
            for tail in leaves(child):
                yield (index, *tail)
    else:
        yield ()


def mutations(good):
    # Edit every scalar in every table independently, leaving later
    # observations unchanged. A final-state-only check would miss most edits.
    cases, failures = [], []
    for i, frame in enumerate(good["frames"]):
        for path in leaves(frame["observed"]):
            damaged = deepcopy(good)
            target = damaged["frames"][i]["observed"]
            for key in path[:-1]:
                target = target[key]
            old = target[path[-1]]
            target[path[-1]] = old + (1 if type(old) is int else "X")
            cases.append(damaged)
            reason = {"usage": "usage_mismatch", "holds": "reservation_mismatch",
                      "charges": "provider_mismatch", "acknowledgements": "acknowledgement_mismatch"}
            failures.append((i, reason[path[0]]))

    for i, table, reason in [(2, "holds", "reservation_mismatch"), (6, "charges", "provider_mismatch"),
                             (7, "acknowledgements", "acknowledgement_mismatch")]:
        for edit in (list.reverse, list.pop):
            damaged = deepcopy(good)
            edit(damaged["frames"][i]["observed"][table])
            cases.append(damaged)
            failures.append((i, reason))
    for key, value, reason in [("request", 30, "unknown_request"), ("exitCode", 0, "impossible_exit")]:
        damaged = deepcopy(good)
        damaged["frames"][3][key] = value
        cases.append(damaged)
        failures.append((3, reason))
    damaged = deepcopy(good)
    charges = damaged["frames"][6]["observed"]["charges"]
    charges[0]["bill"]["requestId"] = charges[1]["bill"]["requestId"]
    cases.append(damaged)
    failures.append((6, "duplicate_business_charge"))
    for report, (index, error) in zip(simulate(cases), failures, strict=True):
        assert not report["valid"] and report["index"] == index and report["error"] == error, report
    return len(cases)


if __name__ == "__main__":
    source = reproduce()
    count = mutations(source)
    normal, faulty = pairs()
    extra = gates()
    print(f"SQLite settlement: 3 exact captures, {normal} crash pairs, {faulty} split commits, "
          f"{extra} authorization histories, {count} rejected mutations")
