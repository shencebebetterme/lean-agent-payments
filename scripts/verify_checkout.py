#!/usr/bin/env python3
"""Verify an offline AP2 + x402 recording and a byte-exact Lean certificate."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
BIN = ROOT / ".lake/build/bin/payments"


class Mismatch(Exception):
    """Observed SDK data or the supplied certificate disagrees."""


def unique(pairs):
    obj = dict(pairs)
    if len(pairs) != len(obj):
        raise ValueError("duplicate JSON key")
    return obj


def integer(s):
    n = int(s)
    if not 0 <= n < 2**53 or str(n) != s:
        raise ValueError("expected nonnegative safe JSON integer")
    return n


def reject_number(_):
    raise ValueError("expected an integer")


def parse(data):
    return json.loads(data.decode("utf8"), object_pairs_hook=unique, parse_int=integer,
                      parse_float=reject_number, parse_constant=reject_number)


def canonical(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"), allow_nan=False)


def same(path, actual, expected):
    # Python's True == 1 is inappropriate for typed wire fields.
    if type(actual) is not type(expected):
        raise Mismatch("observation mismatch at " + path)
    if isinstance(expected, dict):
        if actual.keys() != expected.keys():
            raise Mismatch("observation mismatch at " + path + " (fields)")
        for key, value in expected.items():
            same(path + "." + key, actual[key], value)
    elif isinstance(expected, list):
        if len(actual) != len(expected):
            raise Mismatch("observation mismatch at " + path + ".length")
        for i, value in enumerate(expected):
            same(f"{path}[{i}]", actual[i], value)
    elif actual != expected:
        raise Mismatch("observation mismatch at " + path)


def simulate(rows):
    if not rows:
        return []
    p = subprocess.run([BIN], cwd=ROOT, capture_output=True, text=True,
                       input="".join(canonical(row) + "\n" for row in rows))
    if p.returncode:
        raise ValueError("payments failed " + (p.stdout or p.stderr).strip())
    # A literal Unicode line separator inside a JSON string is data.
    result = [json.loads(line) for line in p.stdout.removesuffix("\n").split("\n")]
    if len(result) != len(rows):
        raise ValueError("incomplete payments output")
    return result


def body(item):
    a = item["accepted"]
    return {"x402Version": 2, "paymentRequirements": item["order"]["terms"],
            "paymentPayload": {
                "x402Version": 2, "resource": {"url": a["resource"]}, "accepted": a["terms"],
                "payload": {"requestId": a["requestId"]},
                "extensions": {"payment-identifier": item["extension"]}}}


def validate_reply(reply):
    if reply["kind"] in ("timeout", "malformed"):
        if set(reply) != {"kind"}:
            raise ValueError("unexpected reply field")
        return
    if set(reply) != {"kind", "response"}:
        raise ValueError("unsupported reply fields")
    if set(reply["response"]) - {"success", "network", "transaction", "errorReason", "amount"}:
        raise ValueError("unsupported response field")


def validate(doc, trace):
    if not isinstance(doc, dict) or doc.get("mode") != "checkout":
        raise ValueError("expected checkout input")
    if not isinstance(trace, dict) or set(trace) != {"input", "observed", "calls"}:
        raise ValueError("expected input, observed and calls in SDK transcript")
    same("input", trace["input"], doc)
    model, = simulate([doc])
    if not doc["submissions"]:
        raise ValueError("empty checkout recording")
    same("observed", trace["observed"], model)
    if not isinstance(trace["calls"], list):
        raise ValueError("expected calls array")
    same("calls.length", len(trace["calls"]), len(doc["submissions"]))
    usage = doc["usage"]
    ap2_inputs, expected = [], []
    for item, row in zip(doc["submissions"], model["decisions"], strict=True):
        for name in ("first", "second"):
            validate_reply(item[name])
        info = (item["extension"] or {}).get("info")
        if isinstance(info, dict) and set(info) - {"id", "required"}:
            raise ValueError("unsupported payment identifier field")
        sdk = row["sdk"]
        invoked = sdk is not None or row["status"] in ("exact_denied", "sdk_denied")
        if invoked:
            ap2_inputs.append(dict(mode="ap2", policy=doc["policy"], usage=usage, payment=item["payment"]))
        http = []
        if sdk is not None:
            request = body(item)
            if sdk["verifyCalls"]:
                http.append({"path": "/verify", "body": request, "reply": {"kind": item["verify"]}})
            replies = [item["first"], item["second"]][:sdk["settleCalls"]]
            http.extend({"path": "/settle", "body": request, "reply": r} for r in replies)
        expected.append((http, invoked))
        usage = row["usage"]
    answers = iter(zip(ap2_inputs, simulate(ap2_inputs), strict=True))
    for i, (http, invoked) in enumerate(expected):
        ap2 = None
        if invoked:
            args, result = next(answers)
            ap2 = {k: args[k] for k in ("policy", "usage", "payment")}
            ap2.update(sdk=result["sdk"], sdkBudgetCents=result["sdkBudgetCents"])
        same(f"calls[{i}]", trace["calls"][i], {"http": http, "ap2": ap2})


# Emit only fixed constructors, validated numerals and non-interpolated strings.
# Quotes, backslashes, controls and Unicode are encoded as character numbers.
def string(s):
    if not isinstance(s, str):
        raise ValueError("expected string")
    if all(32 <= ord(c) < 127 and c not in '"\\' for c in s):
        return '"' + s + '"'
    s.encode("utf8", "strict")
    chars = ", ".join(f"Char.ofNat {ord(c)}" for c in s)
    return "(String.ofList [" + chars + "])"


def nat(n):
    if type(n) is int and 0 <= n < 2**53:
        return str(n)
    if isinstance(n, str) and re.fullmatch(r"0|[1-9][0-9]*", n):
        return n
    raise ValueError("expected unsigned integer literal")


def flag(x):
    if type(x) is not bool:
        raise ValueError("expected boolean")
    return "true" if x else "false"


def literal(*fields):
    return "⟨" + ", ".join(fields) + "⟩"


def vector(items):
    return "[" + ", ".join(items) + "]"


def optional(x, encoder):
    return "none" if x is None else "(some " + encoder(x) + ")"


def merchant(m):
    return literal(*(string(m[k]) for k in ("id", "name", "website")))


def usage(u):
    return literal(nat(u["spent"]), nat(u["uses"]))


def policy(p):
    return literal(string(p["currency"]), nat(p["minimum"]), nat(p["maximum"]),
                   nat(p["budgetCents"]), nat(p["maxUses"]), vector(map(merchant, p["allowedPayees"])),
                   vector(map(string, p["allowedInstruments"])), string(p["reference"]))


def payment(p):
    return literal(string(p["currency"]), nat(p["amount"]), merchant(p["payee"]),
                   string(p["instrument"]), string(p["openCheckoutHash"]))


def quote(q):
    m = q["mandate"]
    mandate = literal(*(string(m[k]) for k in ("requestId", "resource", "network", "asset", "payTo")),
                      nat(m["cap"]))
    return literal(mandate, string(q["merchantId"]), string(q["instrument"]), string(q["checkoutHash"]),
                   nat(q["cents"]), nat(q["atomic"]), string(q["method"]), string(q["operationRef"]))


def terms(t):
    return literal(*(string(t[k]) for k in ("scheme", "network", "asset", "payTo")),
                   nat(t["amount"]), nat(t["maxTimeoutSeconds"]))


def order(o):
    return literal(string(o["requestId"]), string(o["resource"]), terms(o["terms"]))


def echo(extension):
    if extension is None:
        return ".absent"
    info = extension.get("info")
    if not isinstance(info, dict) or ("id" in info and not isinstance(info["id"], str)):
        return "(.malformed none)"
    key = optional(info.get("id"), string)
    if type(info.get("required")) is not bool:
        return f"(.malformed {key})"
    return f'(.info {flag(info["required"])} {key})'


def verification(kind):
    if kind not in ("valid", "denied", "httpError", "timeout", "malformed"):
        raise ValueError("unsupported verification")
    return "." + kind


def reply(r):
    kind = r["kind"]
    if kind in ("timeout", "malformed"):
        return "." + kind
    if kind not in ("result", "httpError"):
        raise ValueError("unsupported reply")
    x = r["response"]
    response = literal(flag(x["success"]), string(x["network"]), string(x["transaction"]),
                       string(x.get("errorReason", "")))
    return f'(.{kind} {response} {optional(x.get("amount"), nat)})'


def submission(item):
    purchase = "⟨" + ",\n      ".join([quote(item["quote"]), payment(item["payment"]),
        order(item["order"]), order(item["accepted"]), string(item["method"]),
        string(item["operationRef"])]) + "⟩"
    script = literal(verification(item["verify"]), reply(item["first"]), reply(item["second"]))
    return "⟨" + ",\n    ".join([echo(item["extension"]), purchase, script]) + "⟩"


def sdk(x):
    return literal(string(x["outcome"]), nat(x["verifyCalls"]), nat(x["settleCalls"]),
                   optional(x.get("success"), flag), optional(x.get("amount"), nat),
                   *(string(x.get(k, "")) for k in ("network", "transaction", "errorReason")))


def permit(p):
    return "(" + ", ".join(string(p[k]) for k in ("requestId", "network", "transaction")) + ")"


def observed_ap2(check):
    return "(" + ", ".join([usage(check["usage"]), flag(check["sdk"]), nat(check["sdkBudgetCents"])]) + ")"


def exchange(entry):
    packet = entry["body"]
    payload = packet["paymentPayload"]
    accepted = literal(string(payload["payload"]["requestId"]), string(payload["resource"]["url"]),
                       terms(payload["accepted"]))
    response = (".inl " + verification(entry["reply"]["kind"]) if entry["path"] == "/verify"
                else ".inr " + reply(entry["reply"]))
    return literal(terms(packet["paymentRequirements"]), accepted,
                   echo(payload["extensions"]["payment-identifier"]), response)


def reading(row, calls):
    http = "[" + ",\n      ".join(map(exchange, calls["http"])) + "]"
    return "⟨" + ",\n    ".join([string(row["status"]), optional(row["cachedStatus"], string),
        optional(row["sdk"], sdk), usage(row["usage"]), optional(row["permit"], permit),
        optional(calls["ap2"], observed_ap2), http]) + "⟩"


def certificate(input_bytes, trace_bytes):
    doc, trace = parse(input_bytes), parse(trace_bytes)
    validate(doc, trace)
    observed = trace["observed"]
    items = ",\n  ".join(map(submission, doc["submissions"]))
    rows = ",\n  ".join(reading(r, c) for r, c in
                          zip(observed["decisions"], trace["calls"], strict=True))
    proof = f"""import Payments.CheckoutEvidence

-- scripts/verify_checkout.py checks the byte digests outside Lean.
-- Input SHA-256 {hashlib.sha256(input_bytes).hexdigest()}
-- SDK transcript SHA-256 {hashlib.sha256(trace_bytes).hexdigest()}
open Payments Payments.Checkout
namespace ConcreteCheckout
set_option maxRecDepth 8192
set_option maxHeartbeats 4000000

def limits : AP2.Policy := {policy(doc["policy"])}
def prior : AP2.Usage := {usage(doc["usage"])}
def submissions : List Submission := [
  {items}]

-- Actual host decisions, usage, permits, AP2 evaluations and visited HTTP exchanges.
def observed : Report := ⟨[
  {rows}],
  {usage(observed["usage"])}, {nat(observed["reservations"])}, {nat(observed["permits"])}⟩

theorem agrees : report limits prior submissions = observed := by decide +kernel

theorem accounted : SafeReport limits prior submissions observed := by
  rw [← agrees]
  exact report_safe limits prior submissions (by unfold AP2.Within; decide +kernel)

theorem reserved :
    let final := submissions.foldl (advance limits) ({{usage := prior}} : Store)
    observed.usage.spent = prior.spent + (final.rows.map (fun e => e.purchase.payment.amount)).sum := by
  rw [← agrees]
  exact (trace_safe limits prior submissions (by unfold AP2.Within; decide +kernel)).2.1

#print axioms agrees
#print axioms accounted
#print axioms reserved
end ConcreteCheckout
"""
    return proof.encode("utf8"), observed


def verify(args):
    proof, observed = certificate(args.input.read_bytes(), args.trace.read_bytes())
    if not args.write:
        with args.proof.open("rb") as candidate:
            if candidate.read(len(proof) + 1) != proof:
                raise Mismatch("certificate mismatch with original checkout or SDK bytes")
    with tempfile.TemporaryDirectory(prefix="checkout-proof-") as directory:
        generated = Path(directory) / "Checkout.lean"
        generated.write_bytes(proof)
        p = subprocess.run(["lake", "env", "lean", "-DwarningAsError=true", generated],
                           cwd=ROOT, capture_output=True, text=True)
        if p.returncode:
            raise ValueError("kernel check failed " + (p.stdout or p.stderr).strip())
        if args.write:
            with open(args.proof, "xb", opener=lambda name, flags: os.open(name, flags, 0o600)) as target:
                target.write(proof)
    return {"checked": len(observed["decisions"]), "permits": observed["permits"],
            "reservations": observed["reservations"], "usage": observed["usage"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("input", type=Path)
    parser.add_argument("trace", type=Path)
    parser.add_argument("proof", type=Path)
    parser.add_argument("--write", action="store_true", help="create a new checked proof")
    try:
        print(json.dumps(verify(parser.parse_args())))
        return 0
    except Mismatch as err:
        print(json.dumps({"error": str(err)}), file=sys.stderr)
        return 1
    except (OSError, ValueError, RecursionError, KeyError, TypeError, AttributeError) as err:
        print(json.dumps({"error": str(err)}), file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
