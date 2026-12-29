#!/usr/bin/env python3
"""Audit independently read SQLite settlement histories and replay their Lean certificates."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory

# Reuse the checkout parser's strict JSON number/key policy and safe encoders.
import verify_checkout as wire

ROOT = Path(__file__).resolve().parents[1]


def request(item):
    blank = {"kind": "timeout"}
    return wire.submission(dict(item, first=blank, second=blank))


def bill(row):
    return wire.literal(*(wire.string(row[k]) for k in
                          ("key", "requestId", "operationRef", "network", "asset", "payTo")),
                        wire.nat(row["atomic"]), wire.nat(row["cents"]))


def statements(doc, result):
    if result["valid"]:
        return """theorem checked : accepts limits prior requests sample = true := by decide +kernel

theorem insured : SafeTrace limits prior requests sample :=
  Payments.Settlement.sound checked

theorem balanced (f : Frame) (hf : f ∈ sample) :
    let v := f.observed
    v.usage.spent = prior.spent + (v.acknowledgements.map Charge.cents).sum +
      (v.unconfirmed.map Charge.cents).sum + (v.uncharged.map Bill.cents).sum :=
  (insured.every f hf).balance

theorem sameCharge {a b : Frame} (ha : a ∈ sample) (hb : b ∈ sample) {x y : Charge}
    (hx : x ∈ a.observed.charges) (hy : y ∈ b.observed.charges)
    (same : x.bill.key = y.bill.key ∨ x.bill.requestId = y.bill.requestId) : x = y :=
  insured.same_charge ha hb hx hy same

#print axioms checked
#print axioms insured
#print axioms balanced
#print axioms sameCharge"""
    index = wire.nat(result["index"])
    reason = wire.string(result["error"])
    refusal = f"""theorem rejected : accepts limits prior requests sample = false := by decide +kernel

theorem diagnosed :
    firstFailure limits requests (initial prior) sample 0 = some ({index}, {reason}) :=
  by decide +kernel

#print axioms rejected
#print axioms diagnosed"""
    if result["error"] in ("duplicate_charge", "duplicate_business_charge"):
        field = "once" if result["error"] == "duplicate_charge" else "oncePerOrder"
        refusal += f"""

theorem uncovered : ¬SafeTrace limits prior requests sample := by
  intro h
  exact absurd (h.every sample[{index}] (List.getElem_mem _)).{field} (by decide +kernel)

#print axioms uncovered"""
    if doc["usage"]["spent"] + result["chargedCents"] > doc["policy"]["budgetCents"]:
        refusal += f"""

theorem overBudget :
    prior.spent + (sample[{index}].observed.paid.map Bill.cents).sum > limits.budgetCents :=
  by decide +kernel

#print axioms overBudget"""
    return refusal


def certificate(data, doc, result):
    # Share identical observed bill values for readability. Each row in each
    # table is emitted, including repeats, original order and transaction IDs.
    values = {}

    def reference(row):
        return values.setdefault(bill(row), f"row{len(values)}")

    def entry(row):
        return wire.literal(wire.nat(row["tx"]), reference(row["bill"]))

    def frame(f):
        v = f["observed"]
        observed = wire.literal(wire.usage(v["usage"]), wire.vector(map(reference, v["holds"])),
                                wire.vector(map(entry, v["charges"])),
                                wire.vector(map(entry, v["acknowledgements"])))
        return wire.literal(wire.nat(f["request"]), wire.nat(f["exitCode"]), observed)

    requests = ",\n  ".join(map(request, doc["requests"]))
    frames = ",\n  ".join(map(frame, doc["frames"]))
    bills = "\n".join(f"def {name} : Bill := {literal}" for literal, name in values.items())
    proof = f"""import Payments.SettlementSafety

-- scripts/verify_settlement.py checks the byte digest outside Lean.
-- Recording SHA-256 {hashlib.sha256(data).hexdigest()}
open Payments Payments.Settlement
namespace SettlementReplay
set_option maxRecDepth 16384
set_option maxHeartbeats 8000000

def limits : AP2.Policy := {wire.policy(doc["policy"])}
def prior : AP2.Usage := {wire.usage(doc["usage"])}
def requests : List Checkout.Submission := [
  {requests}]

{bills}

-- Request slot, process exit code and post-exit journal projections.
def sample : List Frame := [
  {frames}]

{statements(doc, result)}
end SettlementReplay
"""
    return proof.encode("utf-8")


def verify(args):
    data = args.input.read_bytes()
    doc = wire.parse(data)
    if not isinstance(doc, dict) or doc.get("mode") != "settlement":
        raise ValueError("expected settlement input")
    result, = wire.simulate([doc])
    if args.write or args.verify:
        proof = certificate(data, doc, result)
        if args.verify:
            with args.verify.open("rb") as candidate:
                if candidate.read(len(proof) + 1) != proof:
                    raise ValueError("certificate mismatch with settlement recording")
        # Never compile the supplied file, even if the bytes matched.
        with TemporaryDirectory(prefix="settlement-proof-") as directory:
            source = Path(directory) / "Replay.lean"
            source.write_bytes(proof)
            run = subprocess.run(["lake", "env", "lean", "--trust=0", "-s64000",
                                  "-DwarningAsError=true", f"--root={directory}", source],
                                 cwd=ROOT, capture_output=True, text=True)
            if run.returncode:
                raise ValueError("kernel check failed " + (run.stdout or run.stderr).strip())
        if args.write:
            with open(args.write, "xb", opener=lambda path, flags: os.open(path, flags, 0o600)) as out:
                out.write(proof)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path, help="recorded settlement JSON")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--write", type=Path, help="create a checked certificate, including for refusals")
    mode.add_argument("--verify", type=Path, help="compare bytes and recheck the generated proof")
    try:
        result = verify(parser.parse_args())
        print(json.dumps(result, sort_keys=True))
        return 0 if result["valid"] else 1
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RecursionError) as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
