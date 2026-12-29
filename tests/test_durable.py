"""Compare the Lean scheduler to a separate SQLite ledger for synthetic checkouts.

The SQL oracle is deliberately restricted to the fixture's trusted AP2 bindings
and first-pending retry script. Broader protocol cases live in test_cli.py and
the SDK comparisons. No Lean output is used to drive an oracle decision.
"""
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
from threading import Barrier


EXAMPLE = json.loads(Path("examples/durable.json").read_text())
BASE = EXAMPLE["submissions"][0]
RESTART = {"op": "restart"}


def lean(cases, status=0):
    p = subprocess.run([".lake/build/bin/payments"], text=True, capture_output=True,
                       input="".join(json.dumps(x) + "\n" for x in cases))
    assert p.returncode == status, (p.returncode, p.stderr, p.stdout[-500:])
    outputs = list(map(json.loads, p.stdout.splitlines()))
    assert len(outputs) == len(cases)
    return outputs


def job(tag, *, key=None, order=None, tx=None, cents=29, outcome="ready"):
    a = deepcopy(BASE)
    key = key or "pay_0123456789ABCDEF_" + tag
    order = order or "job-" + tag
    tx = tx or "tx-" + tag
    a["extension"]["info"]["id"] = key
    for obj in (a["quote"]["mandate"], a["order"], a["accepted"]):
        obj.update(requestId=order, resource="https://example.org/" + tag)
    a["operationRef"] = a["quote"]["operationRef"] = "normalized-" + tag
    a["quote"]["cents"] = a["payment"]["amount"] = cents
    for attempt in ("first", "second"):
        a[attempt]["response"]["transaction"] = tx
    if outcome == "pending":
        a["second"] = a["first"]
    elif outcome == "review":
        a["second"]["response"]["amount"] = "49"
    else:
        assert outcome == "ready"
    return a


def ticket(a):
    return dict(key=a["extension"]["info"]["id"], requestId=a["order"]["requestId"],
                resource=a["order"]["resource"], method=a["method"],
                operationRef=a["operationRef"], network=a["order"]["terms"]["network"],
                transaction=a["first"]["response"]["transaction"])


def case(jobs, events, *, budget=100, uses=4, previous=0):
    state = deepcopy(EXAMPLE["checkpoint"])
    state["policy"].update(budgetCents=budget, maxUses=uses)
    state["usage"]["spent"] = previous
    return dict(mode="durable", checkpoint=state, submissions=jobs, events=events)


def stream(worker, index, job):
    return [dict(op="prepare", worker=worker, index=index),
            dict(op="commit", worker=worker, index=index),
            dict(op="receive", ticket=ticket(job)), dict(op="ack", ticket=ticket(job))]


def shuffles(xs, ys):
    if not xs or not ys:
        yield xs + ys
    if xs and ys:
        for zs in shuffles(xs[1:], ys):
            yield xs[:1] + zs
        for zs in shuffles(xs, ys[1:]):
            yield ys[:1] + zs


def canonical(x):
    return json.dumps(x, sort_keys=True, separators=(",", ":"))


class SQLite:
    """Separate connections commit independently. Every receiver effect is a keyed row."""

    def __init__(self, example, path=":memory:"):
        init = example["checkpoint"]
        assert not init["log"]
        self.policy = init["policy"]
        self.usage = init["usage"]
        self.inputs = example["submissions"]
        self.work = {}
        self.path = path
        self.connect()
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS debits(
                payment TEXT PRIMARY KEY, request TEXT UNIQUE, amount INTEGER,
                fingerprint TEXT, network TEXT, tx TEXT, ticket TEXT UNIQUE);
            CREATE TABLE IF NOT EXISTS effects(
                payment TEXT PRIMARY KEY, request TEXT UNIQUE, network TEXT, tx TEXT,
                ticket TEXT UNIQUE REFERENCES debits(ticket), UNIQUE(network,tx));
            CREATE TABLE IF NOT EXISTS confirmations(
                ticket TEXT PRIMARY KEY REFERENCES effects(ticket));
        """)

    def connect(self):
        self.db = sqlite3.connect(self.path, isolation_level=None)
        self.db.execute("PRAGMA foreign_keys=ON")

    def version(self):
        return self.db.execute("SELECT count(*) FROM debits").fetchone()[0]

    def usage_now(self):
        spent, used = self.db.execute("SELECT coalesce(sum(amount),0), count(*) FROM debits").fetchone()
        return dict(spent=self.usage["spent"] + spent, uses=self.usage["uses"] + used)

    def checkout(self, a):
        key = a["extension"]["info"]["id"]
        request = a["order"]["requestId"]
        fingerprint = canonical({k: v for k, v in a.items()
                                 if k not in ("first", "second", "verify", "extension")})
        cached = self.db.execute("SELECT fingerprint FROM debits WHERE payment=?", (key,)).fetchone()
        if cached:
            return ("cached" if cached[0] == fingerprint else "conflict"), None
        if self.db.execute("SELECT 1 FROM debits WHERE request=?", (request,)).fetchone():
            return "duplicate_request", None

        u = self.usage_now()
        cents = a["payment"]["amount"]
        total = cents + u["spent"]
        budget = self.policy["budgetCents"]
        if u["uses"] >= self.policy["maxUses"] or total > budget:
            return "exact_denied", None
        if total > int((budget / 100) * 100):
            return "sdk_denied", None

        t = ticket(a)
        net, tx = t["network"], t["transaction"]
        assert a["first"]["response"]["errorReason"] == "settlement_pending"
        r = a["second"]["response"]
        assert r["transaction"] == tx and r["network"] == net and a["verify"] == "valid"
        if not r["success"]:
            status = "pending"
        elif r.get("amount") != a["order"]["terms"]["amount"]:
            status = "review"
        elif self.db.execute("SELECT 1 FROM debits WHERE network=? AND tx=?", (net, tx)).fetchone():
            status = "reused_tx"
        else:
            status = "ready"
        issued = t if status == "ready" else None
        self.db.execute("INSERT INTO debits VALUES (?,?,?,?,?,?,?)",
                        (key, request, cents, fingerprint, net, tx, canonical(t) if issued else None))
        return status, issued

    def change(self, event):
        op = event["op"]
        if op == "commit":
            who = event["worker"]
            if who not in self.work:
                return "not_prepared", None
            index, expected = self.work[who]
            if index != event["index"]:
                return "wrong_input", None
            del self.work[who]
            if expected != self.version():
                return "stale", None
            return self.checkout(self.inputs[index])
        t = event["ticket"]
        if op == "receive":
            changed = self.db.execute("""
                INSERT OR IGNORE INTO effects SELECT payment,request,network,tx,ticket
                FROM debits WHERE ticket=?""", (canonical(t),)).rowcount
            if changed:
                return "applied", None
            exists = self.db.execute("SELECT 1 FROM effects WHERE ticket=?", (canonical(t),)).fetchone()
            return ("duplicate_delivery" if exists else "no_permit"), None
        assert op == "ack"
        changed = self.db.execute("""
            INSERT OR IGNORE INTO confirmations SELECT ticket FROM effects WHERE ticket=?
        """, (canonical(t),)).rowcount
        if changed:
            return "acked", None
        exists = self.db.execute("SELECT 1 FROM confirmations WHERE ticket=?", (canonical(t),)).fetchone()
        return ("already_acked" if exists else "no_receipt"), None

    def event(self, event):
        op = event["op"]
        if op == "prepare":
            who = event["worker"]
            if who in self.work:
                return "busy", None
            self.work[who] = event["index"], self.version()
            return "prepared", None
        if op == "crash":
            self.work.pop(event["worker"], None)
            return "crashed", None
        if op == "restart":
            self.work.clear()
            if self.path != ":memory:":
                self.db.close()
                self.connect()
            return "recovered", None
        with self.db:
            self.db.execute("BEGIN IMMEDIATE")
            return self.change(event)

    def tickets(self, table):
        q = f"SELECT ticket FROM {table} WHERE ticket IS NOT NULL ORDER BY rowid"
        return [json.loads(row[0]) for row in self.db.execute(q)]

    def summary(self):
        issued, received, acked = [self.tickets(table) for table in
                                   ("debits", "effects", "confirmations")]
        return dict(usage=self.usage_now(), reservations=self.version(), issued=issued,
                    received=received, acked=acked, outbox=[t for t in issued if t not in acked])


def compare(cases):
    count = 0
    for c, r in zip(cases, lean(cases)):
        db = SQLite(c)
        log = []
        assert len(c["events"]) == len(r["timeline"])
        for e, entry in zip(c["events"], r["timeline"]):
            old = db.version()
            code, permit = db.event(e)
            if db.version() > old:
                log.append(dict(op="reserve", submission=c["submissions"][e["index"]]))
            if code in ("applied", "acked"):
                log.append(e)
            expected = dict(status=code, permit=permit, usage=db.usage_now(),
                            reservations=db.version(), received=len(db.tickets("effects")),
                            acked=len(db.tickets("confirmations")))
            assert entry == expected, (e, entry, expected)
            count += 1
        summary = db.summary()
        db.db.close()
        assert all(r[k] == v for k, v in summary.items()), (summary, r)
        assert r["checkpoint"] == dict(c["checkpoint"], log=log)
    print(f"SQLite matched {len(cases)} histories, {count} steps and all checkpoint records")


def races():
    a, b = job("a"), job("b")
    left = stream("alice", 0, a)
    cases = [EXAMPLE]
    for other, budget in [(b, 50), (b, 100), (a, 100), (job("other", tx="tx-a"), 100)]:
        right = stream("bob", 1, other)
        for xs in shuffles(left, right):
            cases.append(case([a, other], xs + right + left, budget=budget))
    for other in [job("c", key=ticket(a)["key"]), job("d", order=ticket(a)["requestId"]),
                  job("e", outcome="pending"), job("f", outcome="review")]:
        right = stream("bob", 1, other)
        cases.append(case([a, other], left + right + [RESTART] + right))
    for bad in ticket(a):
        forgery = dict(ticket(a), **{bad: "spoof"})
        cases.append(case([a], left[:2] + [dict(op="receive", ticket=forgery),
                                           left[2], dict(op="ack", ticket=forgery), left[3]]))
    cases.extend([case([a], left, budget=29), case([a], left, uses=0),
                  case([a], left, previous=91), case([a], left, previous=11),
                  case([a, b], [left[0], left[0], dict(left[1], index=1)] + left[1:]),
                  case([a, b], left[:1] + [dict(op="crash", worker="alice")] + left[1:])])
    for outcome in ("pending", "review"):
        other = job("c", tx="tx-a", outcome=outcome)
        cases.append(case([a, other], stream("bob", 1, other) + left))
    compare(cases)


def cuts():
    events = EXAMPLE["events"]
    split = range(len(events) + 1)
    before = lean([dict(EXAMPLE, events=events[:i]) for i in split])
    resumed = lean([dict(EXAMPLE, checkpoint=before[i]["checkpoint"], events=events[i:]) for i in split])
    full = lean([dict(EXAMPLE, events=events[:i] + [RESTART] + events[i:]) for i in split])
    for i in split:
        original = full[i]
        assert resumed[i] == dict(original, timeline=original["timeline"][i+1:])
    assert before[9]["received"] == before[9]["outbox"] == [ticket(BASE)]
    assert resumed[9]["outbox"] == [] and resumed[9]["received"] == [ticket(BASE)]

    # A later batch uses index zero for a different input. The checkpoint preserves
    # the old binding and all observations. No host-supplied totals are accepted.
    b = job("b")
    c = dict(EXAMPLE, checkpoint=before[-1]["checkpoint"], submissions=[b],
             events=stream("worker", 0, b))
    after, = lean([c])
    assert after["issued"] == [ticket(BASE), ticket(b)]
    inspection, = lean([dict(c, checkpoint=after["checkpoint"], submissions=[], events=[])])
    assert inspection == dict(after, timeline=[])
    print(f"All {len(resumed)} restart cuts and a new batch with reused array indices matched")


def bad_inputs():
    end, = lean([EXAMPLE])
    cp = end["checkpoint"]
    reserve, receive, ack = cp["log"]
    bad = [[receive], [ack], [reserve, ack], [reserve, reserve], [reserve, receive, receive],
           [reserve, receive, ack, ack], [reserve, dict(receive, ticket=dict(ticket(BASE), key="x"))]]
    outputs = lean([dict(EXAMPLE, checkpoint=dict(cp, log=log)) for log in bad], 2)
    for r, log in zip(outputs, bad):
        assert f"log[{len(log)-1}]" in r["error"], r
    malformed = [dict(EXAMPLE, checkpoint=dict(cp, spent=0)),
                 dict(EXAMPLE, checkpoint=dict(cp, usage=dict(uses=50, spent=200))),
                 dict(EXAMPLE, checkpoint=dict(cp, log=[dict(reserve, accepted=True)]))]
    for ev in [dict(op="prepare", worker="", index=0), dict(op="restart", spare=1),
               dict(op="commit", worker="a", index=2), dict(op="receive", ticket={}),
               dict(op="settle"), dict(op="ack", ticket=dict(ticket(BASE), random=0))]:
        malformed.append(dict(EXAMPLE, events=[ev]))
    assert all("error" in x for x in lean(malformed, 2))
    print(f"Refused {len(bad)} invalid journals and {len(malformed)} malformed documents")


def live_race():
    """Force two SQLite connections to read the same revision before writing."""
    a, b = job("a"), job("b")
    c = case([a,b], [], budget=50)
    orders = [stream("alice", 0, a), stream("bob", 1, b)]
    with TemporaryDirectory() as tmp, ThreadPoolExecutor(max_workers=2) as pool:
        path = Path(tmp) / "race.sqlite"
        db = SQLite(c, path)
        barrier = Barrier(2, timeout=15)

        def compete(work):
            other = SQLite(c, path)
            try:
                for event in work[:-1]:
                    assert other.event(event)[0] == "prepared"
                barrier.wait()
                return other.event(work[-1])[0]
            finally:
                other.db.close()

        outcomes = list(pool.map(compete, [xs[:2] for xs in orders]))
        assert sorted(outcomes) == ["ready", "stale"]
        won = orders[outcomes.index("ready")]
        lost = orders[outcomes.index("stale")]
        assert [db.event(e)[0] for e in lost[:2]] == ["prepared", "exact_denied"]
        assert sorted(pool.map(compete, [[won[2]], [won[2]]])) == ["applied", "duplicate_delivery"]
        assert sorted(pool.map(compete, [[won[3]], [won[3]]])) == ["acked", "already_acked"]
        db.event(RESTART)
        events = [won[0], lost[0], won[1], lost[1], *lost[:2],
                  won[2], won[2], won[3], won[3], RESTART]
        result, = lean([dict(c, events=events)])
        assert [x["status"] for x in result["timeline"]] == [
            "prepared", "prepared", "ready", "stale", "prepared", "exact_denied",
            "applied", "duplicate_delivery", "acked", "already_acked", "recovered"]
        assert all(result[k] == v for k, v in db.summary().items())
        db.db.close()
    print("Two concurrent database connections raced for the last reservation, delivery and ack")


def crash_child(path, index, commit):
    """Intentionally terminate this test process on each side of SQL COMMIT."""
    db = SQLite(EXAMPLE, path)
    events = stream("test", 0, BASE)
    if index == 1:
        db.event(events[0])
    db.db.execute("BEGIN IMMEDIATE")
    verdict, _ = db.change(events[index])
    assert verdict == ["", "ready", "applied", "acked"][index]
    if commit:
        db.db.commit()
    os._exit(73)


def power_loss():
    events = stream("test", 0, BASE)
    with TemporaryDirectory() as tmp:
        path = Path(tmp) / "crash.sqlite"
        for i in (1, 2, 3):
            for commit in (0, 1):
                process = subprocess.run([sys.executable, __file__, "--worker-exit",
                                          str(path), str(i), str(commit)], timeout=20)
                assert process.returncode == 73
                db = SQLite(EXAMPLE, path)
                replay, = lean([dict(EXAMPLE, events=events[:i+commit] + [RESTART])])
                assert all(replay[k] == v for k, v in db.summary().items())
                db.db.close()
    print("SQLite reopen matched six abrupt process exits around reservation, receipt and ack commits")


if __name__ == "__main__":
    if len(sys.argv) == 5 and sys.argv[1] == "--worker-exit":
        crash_child(sys.argv[2], int(sys.argv[3]), int(sys.argv[4]))
    races()
    cuts()
    bad_inputs()
    live_race()
    power_loss()
