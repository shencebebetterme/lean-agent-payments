"""Replay an offline payment journal and append only accepted changes.

Every command starts with a fresh worker pool. The whole batch commits in one
SQLite transaction. Use synthetic fixtures in a trusted local directory.
"""
import argparse
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys


CHECKER = Path(__file__).resolve().parents[1] / ".lake" / "build" / "bin" / "payments"


def unique(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        raise ValueError("duplicate JSON field")
    return obj


def load(text):
    return json.loads(text, object_pairs_hook=unique)


def dump(obj):
    return json.dumps(obj, separators=(",", ":"), allow_nan=False)


def replay(doc):
    if not isinstance(doc, dict) or doc.get("mode") != "durable":
        raise ValueError("expected a durable document")
    result = subprocess.run([CHECKER], input=dump(doc) + "\n", text=True, capture_output=True)
    if result.returncode:
        if result.returncode == 2 and result.stdout:
            raise ValueError(load(result.stdout)["error"])
        raise ValueError(f"payments exited with status {result.returncode}")
    return load(result.stdout)


def checkpoint(db):
    base = db.execute("SELECT policy,opening FROM scope WHERE id=1").fetchone()
    if base is None:
        raise ValueError("missing policy or opening usage")
    log = []
    for seq, record in db.execute("SELECT seq,record FROM writes ORDER BY seq"):
        if seq != len(log):
            raise ValueError(f"missing journal entry {len(log)}")
        log.append(load(record))
    return {"policy": load(base[0]), "usage": load(base[1]), "log": log}


def append(db, start, log):
    db.executemany("INSERT INTO writes(seq,record) VALUES(?,?)",
                   ((i, dump(log[i])) for i in range(start, len(log))))


def run(command, path, doc):
    if command == "create":
        result = replay(doc)
        state = result["checkpoint"]
        # Refuse to replace an existing session with a new empty journal.
        os.close(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
    mode = "ro" if command == "show" else "rw"
    db = sqlite3.connect(path.resolve().as_uri() + "?mode=" + mode, uri=True, timeout=30,
                         isolation_level=None)
    try:
        db.execute("BEGIN" if command == "show" else "BEGIN IMMEDIATE")
        if command == "create":
            db.execute("""CREATE TABLE scope(
                id INTEGER PRIMARY KEY CHECK(id=1),
                policy TEXT NOT NULL, opening TEXT NOT NULL)""")
            db.execute("CREATE TABLE writes(seq INTEGER PRIMARY KEY,record TEXT NOT NULL)")
            db.execute("INSERT INTO scope VALUES(1,?,?)",
                       (dump(state["policy"]), dump(state["usage"])))
            append(db, 0, state["log"])
        else:
            if not isinstance(doc, dict) or set(doc) != {"events", "submissions"}:
                raise ValueError("a batch requires only submissions and events")
            before = checkpoint(db)
            result = replay(dict(doc, mode="durable", checkpoint=before))
            after = result["checkpoint"]
            n = len(before["log"])
            if dict(after, log=after["log"][:n]) != before:
                raise ValueError("replay changed the policy, opening usage or accepted prefix")
            if command == "append":
                append(db, n, after["log"])
        db.commit()
        return result
    finally:
        db.close()  # An uncommitted batch rolls back.


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    for name in ("create", "append", "show"):
        cmd = commands.add_parser(name)
        cmd.add_argument("db", type=Path)
        if name != "show":
            cmd.add_argument("input", help="input JSON file or - for stdin")
    args = parser.parse_args()
    try:
        doc = {"events": [], "submissions": []}
        if args.command != "show":
            doc = load(sys.stdin.read() if args.input == "-" else
                       Path(args.input).read_text(encoding="utf-8"))
        result = run(args.command, args.db, doc)
    except (ValueError, OSError, sqlite3.Error) as error:
        print(dump({"error": str(error)}), file=sys.stderr)
        return 2
    print(dump(result))
    return 0


if __name__ == "__main__":
    sys.exit(main())
