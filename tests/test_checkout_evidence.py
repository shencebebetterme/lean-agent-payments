"""Tamper with live SDK captures, regenerated literals and supplied proof bytes."""
from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path("scripts").resolve()))
import verify_checkout as verifier

INPUT = Path("examples/checkout.json")
TRACE = Path("examples/checkout.sdk.json")
PROOF = Path("examples/proofs/checkout.lean")
REQUEST = json.loads(INPUT.read_bytes())


def check(source, trace, proof, code=0, message=None, write=False):
    args = [sys.executable, "scripts/verify_checkout.py"] + (["--write"] if write else [])
    p = subprocess.run(args + [source, trace, proof], text=True, capture_output=True, timeout=45)
    assert p.returncode == code, (p.returncode, p.stderr[:500])
    if not code:
        return json.loads(p.stdout)
    if message:
        assert message in json.loads(p.stderr)["error"], p.stderr


def leaves(obj):
    if isinstance(obj, dict):
        if not obj:
            yield ()
        for key, value in obj.items():
            for path in leaves(value):
                yield (key, *path)
    elif isinstance(obj, list):
        if not obj:
            yield ()
        for i, value in enumerate(obj):
            for path in leaves(value):
                yield (i, *path)
    else:
        yield ()


def tamper(doc, path):
    copy = deepcopy(doc)
    obj = copy
    for key in path[:-1]:
        obj = obj[key]
    value = obj[path[-1]]
    if type(value) is bool:
        changed = not value
    elif type(value) is int:
        changed = value + 1
    elif isinstance(value, str):
        changed = value + "X"
    else:
        changed = "unexpected"
    obj[path[-1]] = changed
    return copy


def reject(doc, trace):
    try:
        verifier.validate(doc, trace)
    except verifier.Mismatch as error:
        assert "observation mismatch" in str(error)
    else:
        raise AssertionError("altered transcript was accepted")


count = 0
for name, permits in (("checkout", 1), ("checkout-review", 0)):
    source = Path("examples/" + name + ".json")
    evidence = Path("examples/" + name + ".sdk.json")
    proof = Path("examples/proofs/" + name + ".lean")
    assert check(source, evidence, proof)["permits"] == permits
    doc, trace = json.loads(source.read_bytes()), json.loads(evidence.read_bytes())
    for key in ("observed", "calls"):
        for path in leaves(trace[key]):
            reject(doc, tamper(trace, (key, *path)))
            count += 1

# Removing a retry, injecting a phantom request and reversing the calls must all fail.
for op in ("short", "extra", "reordered", "typed"):
    trace = json.loads(TRACE.read_bytes())
    calls = trace["calls"][0]["http"]
    if op == "short":
        calls.pop()
    elif op == "extra":
        calls.append(calls[-1])
    elif op == "reordered":
        calls.reverse()
    else:
        trace["observed"]["permits"] = True
    reject(REQUEST, trace)

with TemporaryDirectory() as dirname:
    root = Path(dirname)
    fresh = root / "Fresh.lean"
    given = root / "Supplied.lean"
    original = root / "Input.json"
    record = root / "Recording.json"
    marker = root / "should-not-exist"
    check(INPUT, TRACE, fresh, write=True)
    assert fresh.read_bytes() == PROOF.read_bytes()
    assert not fresh.stat().st_mode & 0o077
    check(INPUT, TRACE, fresh, code=2, write=True)
    assert fresh.read_bytes() == PROOF.read_bytes()
    check(INPUT, "examples/checkout-invalid.sdk.json", given, 1,
          "observation mismatch at observed.decisions[0].permit.transaction", write=True)
    assert not given.exists()
    original.write_bytes(INPUT.read_bytes() + b"\n")
    record.write_bytes(TRACE.read_bytes() + b"\n")
    check(original, TRACE, fresh, 1, "certificate mismatch")
    check(INPUT, record, fresh, 1, "certificate mismatch")
    given.write_text(fresh.read_text() + f'\n#eval IO.FS.writeFile "{marker}" "unexpected"\n')
    check(INPUT, TRACE, given, 1, "certificate mismatch")
    assert not marker.exists()

    # A duplicate cannot be hidden under an escaped spelling of the key.
    original.write_text(INPUT.read_text().replace('"spent":', '"sp\\u0065nt":80,"spent":'))
    check(original, TRACE, fresh, 2, "duplicate JSON key")
    p = subprocess.run([".lake/build/bin/payments", original], text=True, capture_output=True)
    assert p.returncode == 2 and "duplicate JSON key" in p.stdout

    # A merchant display name is data. Keep quotes, Unicode and newlines out
    # of the source language by representing the whole string as characters.
    hostile = '店铺"\n#eval IO.FS.writeFile "' + str(marker) + '" "unexpected"\n'
    for before, after in ((INPUT, original), (TRACE, record)):
        after.write_text(before.read_text().replace('"Data Lab"', json.dumps(hostile)))
    encoded = root / "Encoded.lean"
    check(original, record, encoded, write=True)
    assert not marker.exists() and "#eval" not in encoded.read_text()

    # Split JSON lines only on ASCII line feeds, even in SDK output.
    for before, after in ((INPUT, original), (TRACE, record)):
        after.write_text(before.read_text().replace("tx-42", r"tx-\u202842"))
    separated = root / "Unicode.lean"
    check(original, record, separated, write=True)
    assert "Char.ofNat 8232" in separated.read_text()

    # Only alter literals in our own freshly generated template. Exercise
    # the kernel independently of the Python digest and transcript checks.
    source = fresh.read_text()
    guesses = [
        ('"result", 1, 2,', '"result", 1, 1,'),
        ('"job-9", "eip155:8453", "tx-42"', '"job-9", "eip155:8453", "tx-43"'),
        ('⟨0, 0⟩, true, 100', '⟨0, 0⟩, true, 99'),
        ('.inr (.httpError ⟨false,', '.inr (.httpError ⟨true,'),
    ]
    for old, new in guesses:
        assert source.count(old) == 1
        forged = root / "Forged.lean"
        forged.write_text(source.replace(old, new))
        p = subprocess.run(["lake", "env", "lean", "-DwarningAsError=true", forged],
                           capture_output=True, text=True, timeout=30)
        assert p.returncode == 1 and ("decide" in p.stdout or "reduced" in p.stdout), p.stdout[:500]

print(f"Verified 2 SDK recordings, rejected {count} field mutations and 4 forged kernel reports")
