"""Serve the pinned Python evaluator locally to the combined JS SDK test."""
import json
import sys
from tempfile import TemporaryDirectory
from ap2_diff import evaluate, load_sdk

with TemporaryDirectory() as work:
    sdk = load_sdk(work)
    for line in sys.stdin:
        accepted, budget = evaluate(sdk, json.loads(line))
        print(json.dumps(dict(sdk=accepted, sdkBudgetCents=budget)), flush=True)
