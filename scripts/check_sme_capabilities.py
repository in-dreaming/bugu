#!/usr/bin/env python3
"""Validate the review ledger's coverage and source/entry references, not product qualification."""
import json
import pathlib
import re
import sys

root = pathlib.Path(__file__).resolve().parents[1]
tasks = root / "docs/tasks_sme"
ledger = json.loads((tasks / "current-capabilities.json").read_text())
legacy = json.loads((tasks / "dependencies.json").read_text())
expected = {t["id"] for t in legacy["tasks"]}
seen = [t["id"] for t in ledger["tasks"]]
assert expected == set(seen) and len(seen) == len(expected) == 27, "task coverage/duplicate"
assert ledger["schema_version"] == 1
assert ledger["release_verdict"] == "NOT_QUALIFIED"
for k, width in (("source_commit",40),("source_tree",40)):
    assert re.fullmatch(r"[0-9a-f]{%d}" % width, ledger[k]), k
registrations = "\n".join(f.read_text() for f in (root / "build_support/sme_tasks").glob("task-*.zon"))
for t in ledger["tasks"]:
    assert t["implementation"] in {"partial","route_changed","unqualified"}, t["id"]
    assert t["qualification"] == "NOT_QUALIFIED", t["id"]
    assert (root / t["source"]).exists(), t["source"]
    assert t["scope"] and t["next_gate"], t["id"]
    if t["entry"]:
        assert re.search(r'\.name\s*=\s*"' + re.escape(t["entry"]) + r'"', registrations), t["entry"]
receipts = ledger.get("receipts", [])
assert len({r["id"] for r in receipts}) == len(receipts), "duplicate receipt"
for r in receipts:
    assert r["task_ids"] and set(r["task_ids"]) <= expected, r["id"]
    assert re.fullmatch(r"[0-9a-f]{40}", r["source_tree"]), r["id"]
    assert r["environment"] and r["entry"] and r["limit"], r["id"]
    assert r["result"] in {"PASS", "FAIL", "NOT_RUN"}, r["id"]
    assert 0 <= r["passed"] <= r["total"], r["id"]
    if r["result"] == "PASS":
        assert r["passed"] == r["total"] and r["total"] > 0, r["id"]
print(f"Ledger integrity PASS: {len(seen)} epics; {sum(t['entry'] is not None for t in ledger['tasks'])} registration locators; release NOT_QUALIFIED (no runtime executed)")
