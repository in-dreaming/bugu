"""Independent metadata checks for ordinary Graph builds using existing fixtures."""
from pathlib import Path
from check_sme_graph_read_process import json_bytes, plan_for
from check_sme_web_draft_process import inventory, require, sha

# The known saved graph has edges dawn->siege->dawn->pursuit.
# Do not derive the expected path from a producer's result.
ROUTE = ["dawn", "siege", "dawn", "pursuit"]
GAIN_ACTION = {"operation": "set_layer_gain", "set_layer_gain": {
    "state": "dawn", "segment": "segment-0-dawn", "layer": "layer-0",
    "expected_gain_db": 0, "gain_db": -12}}
FILES = {
    "bank.smebank": "bank_sha256", "scene-policy.json": "policy_sha256",
    "scene-script.json": "script_sha256",
    "preview-provenance.json": "preview_provenance_sha256",
    "manifest.json": "manifest_sha256"}

def route_plan(snapshot):
    plan = plan_for(snapshot, {"operation": "undo"})
    plan["actions"] = []
    plan["route"] = ROUTE
    return json_bytes(plan)

def gain_plan(snapshot):
    return json_bytes(plan_for(snapshot, GAIN_ACTION))

def check_bundle(root, summary, project, revision, custom=True):
    items = inventory(root)
    require(set(items) == set(FILES), "bundle must have exactly five files")
    for filename, field in FILES.items():
        require(items[filename]["kind"] == "file" and items[filename]["sha256"] == summary[field],
                f"summary lacks exact payload binding: {filename}")
    require(summary["bank_bytes"] == items["bank.smebank"]["bytes"] and
            summary["project_sha256"] == sha(project / "project.toml") and
            summary["document_revision"] == revision and summary["state_count"] == 3 and
            summary["edge_count"] == 3, "bundle source/revision/graph changed")
    if custom:
        require(summary["route_state_count"] == len(ROUTE) and
                summary["route_edge_count"] == len(ROUTE)-1, "custom route length changed")
    return items
