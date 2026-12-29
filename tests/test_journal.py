"""Exercise the offline persistent host across distinct processes."""
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory

from test_durable import BASE, EXAMPLE, RESTART, case, job, lean, stream, ticket


def call(path, action, data=None, *, error=False):
    args = [sys.executable, "scripts/journal.py", action, str(path)]
    if data is not None:
        args.append("-")
    p = subprocess.run(args, input=json.dumps(data), text=True, capture_output=True, timeout=30)
    if error:
        assert p.returncode == 2 and not p.stdout, p
        return json.loads(p.stderr)["error"]
    assert p.returncode == 0, p
    return json.loads(p.stdout)


def batch(submissions, events):
    return dict(submissions=submissions, events=events)


def main():
    with TemporaryDirectory() as tmp:
        path = Path(tmp) / "scope #1?.db"
        call(path, "show", error=True)
        assert not path.exists()
        bad = dict(EXAMPLE, events=[{"op": "bad"}])
        call(path, "create", bad, error=True)
        assert not path.exists()
        # A process ends after receiver commit. Another process can recover and ack.
        start = dict(EXAMPLE, events=EXAMPLE["events"][:9])
        first = call(path, "create", start)
        assert first["received"] == first["outbox"] == [ticket(BASE)]
        call(path, "create", EXAMPLE, error=True)
        call(path, "append", EXAMPLE, error=True)
        # A malformed batch cannot commit even a well-formed prefix.
        bad = dict(submissions=[], events=[EXAMPLE["events"][-1], {"op": "bad"}])
        call(path, "append", bad, error=True)
        assert call(path, "show") == dict(first, timeline=[])
        tail = batch([], EXAMPLE["events"][-2:])
        last = call(path, "append", tail)
        full, = lean([EXAMPLE])
        assert last == dict(full, timeline=full["timeline"][-2:])
        again = call(path, "append", tail)
        assert [x["status"] for x in again["timeline"]] == ["duplicate_delivery", "already_acked"]
        assert call(path, "show") == dict(full, timeline=[])

        # Equal version snapshots are insufficient. The full retained log is rechecked.
        with sqlite3.connect(path) as db:
            db.execute("UPDATE writes SET record=(SELECT record FROM writes WHERE seq=1) WHERE seq=2")
        db.close()
        assert "log[2]" in call(path, "show", error=True)
        with sqlite3.connect(path) as db:
            db.execute("DELETE FROM writes WHERE seq=1")
        db.close()
        assert "entry 1" in call(path, "show", error=True)

        # Concurrent CLI writers run under BEGIN IMMEDIATE. One wins the budget.
        target = Path(tmp) / "race.sqlite"
        init = case([], [], budget=50)
        call(target, "create", init)
        submissions = [job("a"), job("b")]
        batches = [batch([job_], stream("one", 0, job_)[:2]) for job_ in submissions]
        with ThreadPoolExecutor(max_workers=2) as pool:
            out = list(pool.map(lambda b: call(target, "append", b), batches))
        codes = [x["timeline"][-1]["status"] for x in out]
        assert sorted(codes) == ["exact_denied", "ready"]
        win = submissions[codes.index("ready")]
        expected = deepcopy(init)
        expected.update(submissions=[win], events=stream("one", 0, win)[:2] + [RESTART])
        answer, = lean([expected])
        assert call(target, "show") == dict(answer, timeline=[])
        print("Offline journal passed create/resume, failed batch, invalid history and writer race checks")


if __name__ == "__main__":
    main()
