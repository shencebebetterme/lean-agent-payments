#!/usr/bin/env python3
"""Run synthetic AP2/x402 purchases against two isolated on-disk SQLite stores.

No Lean model or SDK participates in this producer. Each worker starts in a
new interpreter. Only the parent observes durable rows, after process exit.
"""
import argparse
from contextlib import closing
from copy import deepcopy
import json
import multiprocessing
import os
from pathlib import Path
import re
import sqlite3
import sys
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[1]
BILL = "key,requestId,operationRef,network,asset,payTo,atomic,cents"
VALUES = ",".join(":" + field for field in BILL.split(","))
BILL_SCHEMA = """
  key TEXT NOT NULL, requestId TEXT NOT NULL, operationRef TEXT NOT NULL,
  network TEXT NOT NULL, asset TEXT NOT NULL, payTo TEXT NOT NULL,
  atomic INTEGER NOT NULL CHECK(atomic > 0),
  cents INTEGER NOT NULL CHECK(cents > 0)"""
# (request slot, exit site). None lets the worker return normally or deny.
RETRY = [(0, 70), (0, 71), (1, 72), (2, None), (1, None),
         (0, 73), (0, 74), (0, 75), (0, None)]
PENDING = [(0, 73), (1, 72), (2, None), (0, None)]


def demonstration():
    """Reuse the checkout preflight. Settlement is performed by SQLite."""
    source = json.loads((ROOT / "examples/checkout.json").read_bytes())
    items = []
    for slot, cents, atomic in [(0, 29, 50), (1, 45, 90), (2, 35, 70)]:
        item = deepcopy(source["submissions"][0])
        del item["first"], item["second"]
        item["extension"]["info"]["id"] = f"pay_sqlite_test_{slot}"
        quote = item["quote"]
        quote.update(cents=cents, atomic=str(atomic), operationRef=f"normalized-job-{slot}")
        quote["mandate"].update(cap="100", requestId=f"job-{slot}",
                                resource=f"https://example.org/data/{slot}")
        item["operationRef"] = quote["operationRef"]
        item["payment"]["amount"] = cents
        for order in (item["order"], item["accepted"]):
            order.update(requestId=f"job-{slot}", resource=f"https://example.org/data/{slot}")
            order["terms"]["amount"] = str(atomic)
        items.append(item)
    return dict(mode="settlement", policy=source["policy"], usage=source["usage"], requests=items)


def connect(file):
    db = sqlite3.connect(file, isolation_level=None)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA foreign_keys=ON")
    db.execute("PRAGMA synchronous=FULL")
    return db


def initialize(root, scenario):
    with closing(connect(root / "payer.sqlite")) as db:
        db.executescript(f"""
            PRAGMA journal_mode=DELETE;
            CREATE TABLE scope(policy TEXT NOT NULL, spent INTEGER NOT NULL, uses INTEGER NOT NULL);
            CREATE TABLE holds({BILL_SCHEMA}, payload TEXT NOT NULL,
                               UNIQUE(key), UNIQUE(requestId));
            CREATE TABLE receipts(key TEXT NOT NULL UNIQUE REFERENCES holds(key),
                                  tx INTEGER NOT NULL UNIQUE);
        """)
        db.execute("INSERT INTO scope VALUES(?,?,?)",
                   (json.dumps(scenario["policy"]), scenario["usage"]["spent"], scenario["usage"]["uses"]))
    with closing(connect(root / "provider.sqlite")) as db:
        # The debit log and the provider's deduplication index are separate
        # tables. The experiment varies whether they commit atomically.
        db.executescript(f"""
            PRAGMA journal_mode=DELETE;
            CREATE TABLE charges(tx INTEGER PRIMARY KEY, {BILL_SCHEMA});
            CREATE TABLE known(key TEXT NOT NULL PRIMARY KEY,
                               tx INTEGER NOT NULL UNIQUE REFERENCES charges(tx));
        """)


def usage(db):
    return dict(db.execute("""
        SELECT spent + coalesce((SELECT sum(cents) FROM holds),0) AS spent,
               uses + (SELECT count(*) FROM holds) AS uses FROM scope
    """).fetchone())


def allowed(policy, prior, item):
    """Independent application preflight for the normalized checkout profile."""
    q, p, order = item["quote"], item["payment"], item["order"]
    m, t = q["mandate"], order["terms"]
    public = p["payee"]
    cap = policy["budgetCents"]
    sdk_cap = int(float(f"{cap // 100}.{cap % 100:02d}") * 100)
    return (
        item["verify"] == "valid" and order == item["accepted"]
        and order["requestId"] == m["requestId"] != "" and order["resource"] == m["resource"] != ""
        and all(t[k] == m[k] != "" for k in ("network", "asset", "payTo"))
        and t["scheme"] == "exact" and 0 < int(t["amount"]) <= int(m["cap"])
        and t["amount"] == q["atomic"] and t["maxTimeoutSeconds"] > 0
        and q["merchantId"] == public["id"] != ""
        and any((peer["id"] == public["id"] if peer["id"] else
                 peer["name"] == public["name"] != "" and peer["website"] == public["website"] != "")
                for peer in policy["allowedPayees"])
        and p["instrument"] == q["instrument"] != "" and p["instrument"] in policy["allowedInstruments"]
        and p["openCheckoutHash"] == q["checkoutHash"] == policy["reference"] != ""
        and p["currency"] == policy["currency"] == "USD" and p["amount"] == q["cents"] > 0
        and policy["minimum"] <= p["amount"] <= policy["maximum"]
        and item["method"] == q["method"] in ("GET", "POST")
        and item["operationRef"] == q["operationRef"] != ""
        and prior["uses"] < policy["maxUses"] and prior["spent"] + p["amount"] <= min(cap, sdk_cap)
    )


def crash(site, target):
    if site == target:
        os._exit(site)  # Leave SQLite to recover. No Python cleanup or rollback.


def reserve(db, item, key):
    if not re.fullmatch(r"[A-Za-z0-9_-]{16,128}", key):
        return False
    payload = json.dumps({k: v for k, v in item.items() if k not in ("extension", "verify")},
                         sort_keys=True, separators=(",", ":"))
    previous = db.execute("SELECT payload FROM holds WHERE key=?", (key,)).fetchone()
    if previous:
        return previous["payload"] == payload
    order = item["order"]
    if db.execute("SELECT 1 FROM holds WHERE requestId=?", (order["requestId"],)).fetchone():
        return False
    policy = json.loads(db.execute("SELECT policy FROM scope").fetchone()[0])
    if not allowed(policy, usage(db), item):
        return False
    terms = order["terms"]
    row = dict(key=key, requestId=order["requestId"], operationRef=item["operationRef"],
               network=terms["network"], asset=terms["asset"], payTo=terms["payTo"],
               atomic=int(terms["amount"]), cents=item["payment"]["amount"], payload=payload)
    db.execute(f"INSERT INTO holds({BILL},payload) VALUES({VALUES},:payload)", row)
    return True


def debit(db, bill, stop, split):
    db.execute("BEGIN IMMEDIATE")
    known = db.execute("SELECT tx FROM known WHERE key=?", (bill["key"],)).fetchone()
    if known:
        tx = known["tx"]
        stored = db.execute(f"SELECT {BILL} FROM charges WHERE tx=?", (tx,)).fetchone()
        if dict(stored) != bill:
            raise ValueError("reused payment ID with changed bill")
    else:
        tx = db.execute(f"INSERT INTO charges({BILL}) VALUES({VALUES})", bill).lastrowid
        if not split:
            db.execute("INSERT INTO known VALUES(?,?)", (bill["key"], tx))
    crash(72, stop)
    db.commit()
    crash(73, stop)
    if split and not known:
        # Fault injection. Death above can leave a real debit without the
        # idempotency row that the next worker consults.
        db.execute("INSERT INTO known VALUES(?,?)", (bill["key"], tx))
    return tx


def worker(root, item, stop, split):
    key = item["extension"]["info"]["id"]
    with closing(connect(root / "payer.sqlite")) as payer:
        payer.execute("BEGIN IMMEDIATE")
        if not reserve(payer, item, key):
            raise SystemExit(10)
        crash(70, stop)
        payer.commit()
        crash(71, stop)
        if payer.execute("SELECT 1 FROM receipts WHERE key=?", (key,)).fetchone():
            return
        row = payer.execute(f"SELECT {BILL} FROM holds WHERE key=?", (key,)).fetchone()
        with closing(connect(root / "provider.sqlite")) as provider:
            tx = debit(provider, dict(row), stop, split)
        payer.execute("BEGIN IMMEDIATE")
        payer.execute("INSERT INTO receipts VALUES(?,?)", (key, tx))
        crash(74, stop)
        payer.commit()
        crash(75, stop)


def integrity(db):
    if db.execute("PRAGMA integrity_check").fetchone()[0] != "ok" or db.execute(
            "PRAGMA foreign_key_check").fetchone():
        raise ValueError("database integrity check failed")


def entries(db, query):
    rows = []
    for record in db.execute(query):
        bill = dict(record)
        rows.append({"tx": bill.pop("tx"), "bill": bill})
    return rows


def observe(root):
    # Independent, newly opened connections. A hot journal can be recovered
    # before the first successful read. No worker output enters these tables.
    with closing(connect(root / "payer.sqlite")) as payer:
        integrity(payer)
        totals = usage(payer)
        holds = [dict(row) for row in payer.execute(f"SELECT {BILL} FROM holds ORDER BY rowid DESC")]
        receipts = entries(payer, f"""SELECT tx,{BILL} FROM receipts JOIN holds USING(key)
                                      ORDER BY receipts.rowid DESC""")
    with closing(connect(root / "provider.sqlite")) as provider:
        integrity(provider)
        charges = entries(provider, f"SELECT tx,{BILL} FROM charges ORDER BY tx DESC")
    return dict(usage=totals, holds=holds, charges=charges, acknowledgements=receipts)


def capture(scenario, schedule, *, split=False):
    context = multiprocessing.get_context("spawn")
    frames = []
    with TemporaryDirectory(prefix="settlement-sqlite-") as scratch:
        root = Path(scratch)
        initialize(root, scenario)
        for slot, site in schedule:
            child = context.Process(target=worker, args=(root, scenario["requests"][slot], site, split))
            child.start()
            child.join(30)
            if child.is_alive():
                child.kill()
                child.join()
                raise TimeoutError("payment worker did not exit")
            code = child.exitcode
            child.close()
            if code not in (0, 10, 70, 71, 72, 73, 74, 75):
                raise ValueError(f"unexpected worker exit {code}")
            frames.append(dict(request=slot, exitCode=code, observed=observe(root)))
    return dict(scenario, frames=frames)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="fresh directory for three JSON traces")
    args = parser.parse_args()
    args.out.mkdir(mode=0o700)
    scenario = demonstration()
    outputs = {}
    for label, schedule, fault in (("retry", RETRY, False), ("pending", PENDING, False),
                                   ("duplicate", RETRY, True)):
        trace = capture(scenario, schedule, split=fault)
        name = f"settlement-{label}.json"
        with (args.out / name).open("x", encoding="utf-8", newline="\n") as f:
            json.dump(trace, f, indent=2)
            f.write("\n")
        outputs[name] = [frame["exitCode"] for frame in trace["frames"]]
    print(json.dumps(dict(python=sys.version.split()[0], sqlite=sqlite3.sqlite_version,
                          exitCodes=outputs)))


if __name__ == "__main__":
    try:
        main()
    except (OSError, sqlite3.Error, ValueError) as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        sys.exit(2)
