"""Check proof issuance, inert verification, strict decoding and typed refutations."""
from copy import deepcopy
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

sys.path.insert(0, str(Path("scripts").resolve()))
import verify_settlement as issuer

ROOT = Path("examples")
INPUT = ROOT / "settlement-retry.json"
EXPECTED = {
    "retry": dict(valid=True, attempts=9, crashes=6, denied=1, reservations=2, spent=74,
                  charges=2, chargedCents=74, acknowledgements=2),
    "pending": dict(valid=True, attempts=4, crashes=2, denied=1, reservations=2, spent=74,
                    charges=1, chargedCents=29, acknowledgements=1),
    "duplicate": dict(valid=False, index=6, error="duplicate_charge", reservations=2, spent=74,
                      charges=3, chargedCents=103, acknowledgements=1),
}


def cli(file, *options, code=0, message=None):
    args = [sys.executable, "-S", "-B", "scripts/verify_settlement.py", file, *options]
    proc = subprocess.run(args, capture_output=True, text=True, timeout=45)
    assert proc.returncode == code, (args, proc.returncode, proc.stdout[:500], proc.stderr[:500])
    report = json.loads(proc.stderr if code == 2 else proc.stdout)
    if message:
        assert message in report["error"], report
    return report


def exercise(folder):
    proofs = {}
    for label, expected in EXPECTED.items():
        source = ROOT / f"settlement-{label}.json"
        recorded = ROOT / "proofs" / f"settlement-{label}.lean"
        target = folder / f"{label}.lean"
        code = 0 if expected["valid"] else 1
        assert cli(source, code=code) == expected
        assert cli(source, "--write", target, code=code) == expected
        assert target.read_bytes() == recorded.read_bytes()
        assert not target.stat().st_mode & 0o077
        assert cli(source, "--verify", recorded, code=code) == expected
        proofs[label] = target

    original = proofs["retry"]
    before = original.read_bytes()
    cli(INPUT, "--write", original, code=2)
    assert original.read_bytes() == before

    def stale(source, proof):
        supplied = proof.read_bytes()
        cli(source, "--verify", proof, code=2, message="certificate mismatch")
        assert proof.read_bytes() == supplied

    for label in ("pending", "duplicate"):
        stale(INPUT, proofs[label])
        stale(ROOT / f"settlement-{label}.json", original)

    moved = folder / "another.json"
    moved.write_bytes(INPUT.read_bytes())
    assert cli(moved, "--verify", original) == EXPECTED["retry"]
    moved.write_bytes(INPUT.read_bytes() + b"\n")
    alternate = folder / "alternate.lean"
    assert cli(moved, "--write", alternate) == EXPECTED["retry"]
    assert alternate.read_bytes() != before
    stale(moved, original)
    stale(INPUT, alternate)

    marker, submitted = folder / "unexpected", folder / "untrusted.lean"
    submitted.write_bytes(before[:-1])
    stale(INPUT, submitted)
    injected = f'\n#eval IO.FS.writeFile "{marker}" "unexpected"\n'
    submitted.write_bytes(before + injected.encode())
    stale(INPUT, submitted)
    assert not marker.exists()

    # JSON strings, including Lean commands, must remain data in regenerated terms.
    adversarial, proof = folder / "merchant.json", folder / "merchant.lean"
    adversarial.write_text(INPUT.read_text().replace('"Data Lab"', json.dumps("商户\u2028" + injected)))
    assert cli(adversarial, "--write", proof) == EXPECTED["retry"]
    assert "Char.ofNat 8232" in proof.read_text() and "#eval" not in proof.read_text()
    assert not marker.exists()


def malformed(folder):
    blank = folder / "absent.lean"
    source = folder / "bad.json"
    original = json.loads(INPUT.read_bytes())
    samples = [b"{}", b"{", b"\xff", INPUT.read_bytes().replace(
        b'"spent": 0', b'"s\\u0070ent": 0, "spent": 0', 1)]
    for number in ("-0", "-1", "1e2", "1.0", "NaN", "9007199254740992", "true"):
        samples.append(INPUT.read_text().replace('"spent": 0', f'"spent": {number}', 1).encode())
    for path, value in [
        (("frames",), []), (("requests",), []), (("usage", "spent"), 101),
        (("policy", "currency"), "EUR"), (("frames", 0, "exitCode"), 2),
        (("frames", 0, "unknown"), "ignored"), (("requests", 0, "first"), {"kind": "timeout"}),
        (("requests", 0, "extension", "info", "extra"), "unsupported"),
        (("requests", 0, "extension", "info", "required"), 1),
        (("requests", 0, "quote", "atomic"), "050"),
        (("requests", 0, "accepted", "terms", "amount"), "9007199254740992"),
        (("frames", 5, "observed", "charges", 0, "tx"), False),
        (("frames", 2, "observed", "holds", 0, "atomic"), "90"),
    ]:
        bad = deepcopy(original)
        current = bad
        for key in path[:-1]:
            current = current[key]
        current[path[-1]] = value
        samples.append(json.dumps(bad).encode())
    for sample in samples:
        source.write_bytes(sample)
        cli(source, "--write", blank, code=2)
        assert not blank.exists()
    return len(samples)


def controls(folder):
    # Use the pinned local generator, never the contents of submitted proof files.
    def generated(label):
        data = (ROOT / f"settlement-{label}.json").read_bytes()
        doc = issuer.wire.parse(data)
        result, = issuer.wire.simulate([doc])
        return issuer.certificate(data, doc, result).decode()

    joint = generated("retry")
    for kind, name in (("pending", "PendingRun"), ("duplicate", "SplitRun")):
        extra = generated(kind).removeprefix("import Payments.SettlementSafety\n")
        joint += extra.replace("namespace SettlementReplay\n", f"namespace {name}\n").replace(
            "end SettlementReplay\n", f"end {name}\n")
    probe = folder / "Control.lean"
    probe.write_text(joint + """
namespace Control
open SettlementReplay

theorem distinct : sample ≠ PendingRun.sample := by decide +kernel

theorem sameInputs :
    limits = SplitRun.limits ∧ prior = SplitRun.prior ∧ requests = SplitRun.requests :=
  ⟨rfl, rfl, rfl⟩

theorem sameExits : sample.map (fun f => (f.request, f.exitCode)) =
    SplitRun.sample.map (fun f => (f.request, f.exitCode)) := by decide +kernel

theorem samePrefix : sample.take 6 = SplitRun.sample.take 6 := by decide +kernel

def changed := sample.modify 6 fun f =>
  let extra := (f.observed.charges.take 1).map (fun c => { c with tx := 3 })
  { f with observed := { f.observed with charges := extra ++ f.observed.charges } }

theorem sameFinal : changed.getLast? = sample.getLast? := by decide +kernel
theorem refuted : ¬accepts limits prior requests changed = true := by decide +kernel
theorem fails : ¬SafeTrace limits prior requests changed := by
  intro h
  exact absurd (h.every changed[6] (List.getElem_mem _)).once (by decide +kernel)

#print axioms refuted
#print axioms fails
end Control
""")
    proc = subprocess.run(["lake", "env", "lean", "--trust=0", "-s64000", "-DwarningAsError=true",
                           f"--root={folder}", probe], text=True, capture_output=True, timeout=45)
    assert proc.returncode == 0, (proc.stdout, proc.stderr)


if __name__ == "__main__":
    with TemporaryDirectory(prefix="settlement-evidence-") as directory:
        scratch = Path(directory)
        exercise(scratch)
        count = malformed(scratch)
        controls(scratch)
    print(f"Settlement proofs: 2 accepted, 1 refusal, {count} malformed inputs, 2 typed refutations")
