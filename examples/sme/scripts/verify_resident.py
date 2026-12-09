#!/usr/bin/env python3
"""Verify a real resident demo bundle, or check script source without compiling.

No PCM or receipts are generated here. The f32 PCM hash remains an observed
runtime hash; a quantized WAV cannot independently reconstruct those exact bytes.
"""
import argparse
import array
import hashlib
import json
import math
from pathlib import Path
import re
import sys
import tomllib
import wave

EXAMPLE = Path(__file__).resolve().parent.parent
HASH = re.compile(r"^[0-9a-f]{64}$")
MAX_FRAMES = 2_880_000
MAX_OUTPUT = 16 * 1024 * 1024


def require(condition, message):
    if not condition:
        raise ValueError(message)


def integer(value):
    return type(value) is int


def name_hash(name):
    value = 14695981039346656037
    for byte in name.encode("utf-8"):
        value = ((value ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return value


def validate_script(script, project=None):
    required = {"schema", "sample_rate", "quantum_frames", "control_block_frames", "seed", "total_frames", "actions"}
    require(set(script) == required, "script fields")
    require(script["schema"] == "bugu.sme.resident-script/v1", "script version")
    require((script["sample_rate"], script["quantum_frames"], script["control_block_frames"]) == (48000, 256, 4096), "script profile")
    require(integer(script["seed"]) and 0 <= script["seed"] < 1 << 64, "seed")
    total = script["total_frames"]
    require(integer(total) and 0 < total <= MAX_FRAMES and total % 256 == 0, "total frame bound")
    require(isinstance(script["actions"], list) and 0 < len(script["actions"]) <= 16, "action bound")
    previous_end = 0
    request = 1
    captured = False
    previous_state = None
    states = {v["id"] for v in project["states"]} if project else None
    edges = {(v["from"], v["to"]) for v in project["transitions"]} if project else None
    for index, action in enumerate(script["actions"]):
        require(set(action) <= {"action_id", "at_frame", "deadline_frame", "operation", "state", "expected"} and set(action) >= {"action_id", "at_frame", "deadline_frame", "operation", "expected"}, "action fields")
        require(integer(action["action_id"]) and action["action_id"] == index + 1, "action ID sequence")
        at, deadline = action["at_frame"], action["deadline_frame"]
        require(integer(at) and integer(deadline) and previous_end <= at < deadline <= total and at % 256 == deadline % 256 == 0, "frame ordering")
        op, expected = action["operation"], action["expected"]
        require(op in {"start", "set_state", "capture", "restore"}, "unsupported operation")
        require(set(expected) == {"request_id", "terminal", "committed_state"}, "expected fields")
        state = expected["committed_state"]
        require(isinstance(state, str) and 0 < len(state.encode()) <= 64, "expected state")
        if states is not None:
            require(state in states, "state absent from author project")
        if op in {"start", "set_state"}:
            require(isinstance(action.get("state"), str) and 0 < len(action["state"].encode()) <= 64, "requested state")
            require((op == "start") == (index == 0), "initial start")
            if states is not None:
                require(action["state"] in states, "requested state absent from project")
            if edges is not None and op == "set_state":
                require((previous_state, action["state"]) in edges, "no authored transition")
            previous_state = action["state"]
        else:
            require(action.get("state") is None, "unexpected state argument")
        if op == "capture":
            require(not captured and expected["request_id"] is None and expected["terminal"] == "capture_ready", "capture contract")
            captured = True
        else:
            require(integer(expected["request_id"]) and expected["request_id"] == request and expected["terminal"] == "executed", "request sequence")
            request += 1
            if op == "restore":
                require(captured, "restore before capture")
        previous_end = deadline
        previous_state = state
    require(script["actions"][0]["operation"] == "start" and script["actions"][0]["at_frame"] == 0, "start frame")
    return script


def check_pcm_metrics(samples, metrics, label):
    require(len(samples) > 0, f"{label}: empty interval")
    peak = max(abs(s) for s in samples) / 32767
    rms = math.sqrt(sum(s * s for s in samples) / len(samples)) / 32767
    require(0 < peak < 1 and rms > 0.00001, f"{label}: silent/clipped WAV")
    require(metrics["finite"] and metrics["non_silent"] and metrics["clipped_samples"] == 0 and metrics["sample_count"] == len(samples), f"{label}: float PCM metrics")
    # Production conversion truncates sample * 32767 toward zero. Each sample
    # error is < 1/32767, hence peak and RMS differences are bounded likewise.
    tolerance = 1 / 32767 + 1e-12
    require(math.isfinite(metrics["peak"]) and math.isfinite(metrics["rms"]) and abs(metrics["peak"] - peak) <= tolerance and abs(metrics["rms"] - rms) <= tolerance, f"{label}: float/WAV quantization mismatch")
    return peak, rms


def check_schedule(report):
    rows = report["observed_schedule"]
    require(isinstance(rows, list) and len(rows) <= 256, "schedule array/budget")
    identity = ("context", "command_id", "plan_id", "phase_id", "transport_epoch", "asset_generation")
    numeric = identity + ("request_id", "planned_frame", "executed_frame", "observed_render_frame", "effective_frame", "target_segment")
    keys = set(numeric) | {"kind", "result", "reason"}
    for row in rows:
        require(set(row) == keys and row["kind"] in {"planned", "executed", "rejected"}, "schedule event fields")
        require(all(integer(row[k]) and row[k] >= 0 for k in numeric), "schedule numeric fields")
    planned = [r for r in rows if r["kind"] == "planned"]
    executed = [r for r in rows if r["kind"] == "executed"]
    duplicates = 0
    for category in (planned, executed):
        seen = set()
        for event in category:
            key = tuple(event[k] for k in identity)
            duplicates += key in seen
            seen.add(key)
    require(report["schedule_duplicate_identities"] == duplicates, "schedule duplicate summary disagrees")
    require(duplicates == 0, "duplicate schedule identity")
    pairs = mismatches = 0
    for event in executed:
        # Same first-matching-public-identity rule as the Zig exporter. Absence
        # remains absence; an executed row is never invented as a planned event.
        match = next((r for r in planned if all(r[k] == event[k] for k in identity)), None)
        if match is not None:
            pairs += 1
            mismatches += match["planned_frame"] != event["executed_frame"]
    command_mismatches = sum(r["planned_frame"] != r["executed_frame"] for r in executed)
    complete = bool(executed) and pairs == len(executed) == len(planned)
    coverage = "paired_events_complete" if complete else "paired_events_incomplete" if planned else "executed_events_only" if executed else "no_events"
    actual = {"planned_execution_pairs": pairs, "schedule_frame_mismatches": mismatches, "schedule_duplicate_identities": duplicates, "observed_planned_commands": len(planned), "observed_executed_commands": len(executed), "executed_command_frame_mismatches": command_mismatches, "schedule_coverage_complete": complete, "schedule_coverage": coverage}
    require(all(report[k] == v for k, v in actual.items()), "schedule summary disagrees with observed events")
    require(mismatches == command_mismatches == 0, "observed planned/executed frame mismatch")
    all_gates = report["resident_execution_passed"] and complete
    result = "failed" if not report["resident_execution_passed"] else "passed" if all_gates else "partial"
    require(report["all_requested_gates_verified"] == all_gates and report["result"] == result, "overall gate classification")
    return actual


def verify_bundle(root):
    manifest = json.loads((root / "artifacts.json").read_text())
    require(manifest["schema"] == "bugu.sme.resident-artifacts/v1", "artifact manifest version")
    require(manifest["resident_execution_passed"] is True, "runtime reported failure")
    expected_files = {"input-script.json", "resident-state.bin", "output.wav", "report.json"}
    records = manifest["files"]
    require(len(records) == len({r["name"] for r in records}), "duplicate artifact")
    require({r["name"] for r in records} <= expected_files and {"input-script.json", "output.wav", "report.json"} <= {r["name"] for r in records}, "artifact inventory")
    require({p.name for p in root.iterdir()} == {r["name"] for r in records} | {"artifacts.json"}, "unlisted output")
    total = 0
    for record in records:
        require(set(record) == {"name", "bytes", "sha256"}, "artifact record fields")
        require(not (root / record["name"]).is_symlink(), "artifact symlink")
        data = (root / record["name"]).read_bytes()
        require(len(data) == record["bytes"] and hashlib.sha256(data).hexdigest() == record["sha256"], "artifact bytes/hash")
        total += len(data)
    require(total == manifest["listed_bytes"] and total + (root / "artifacts.json").stat().st_size <= MAX_OUTPUT and manifest["output_budget_bytes"] == MAX_OUTPUT, "output budget")
    report = json.loads((root / "report.json").read_text())
    require(report["artifacts"] == [r for r in records if r["name"] != "report.json"], "report artifact inventory disagrees")
    script_bytes = (root / "input-script.json").read_bytes()
    script = validate_script(json.loads(script_bytes))
    require(report["schema"] == "bugu.sme.resident-report/v1" and report["scope"] == "authored_resident_offline_intermediate", "report version/scope")
    require(report["resident_execution_passed"] is True and report["error_name"] is None and report["cleanup_error"] is None, "failed report")
    for flag in ("full_task020_complete", "device_verified", "complete_replay_recording", "fresh_owner_replay_verified"):
        require(report[flag] is False, "unsupported complete claim")
    require(report["script_sha256"] == hashlib.sha256(script_bytes).hexdigest(), "script identity")
    normalized = json.loads(json.dumps(script))
    for action in normalized["actions"]:
        action.setdefault("state", None)
    require(report["expected"] == normalized, "expected script changed")
    require(report["rendered_frames"] == script["total_frames"], "render frame count")
    require(report["shutdown"] == {"sample_leases": 0, "live_instances": 0}, "runtime ownership not drained")
    require(report["host_allocator_reservation_bytes"] == 256 * 1024 * 1024 and 0 < report["host_allocator_consumed_at_report_bytes"] <= report["host_allocator_reservation_bytes"], "host memory bound")
    require(report["bank_bytes"] <= 32 * 1024 * 1024, "bank budget")
    for field in ("bank_sha256", "bank_content_sha256", "pcm_float32le_sha256"):
        require(HASH.fullmatch(report[field]) is not None, "invalid hash")
    receipts = report["observed_receipts"]
    require(len(receipts) <= 64 and len(report["observed_actions"]) == len(script["actions"]), "observation budget")
    windows = []
    for expected, observed in zip(script["actions"], report["observed_actions"]):
        require(observed["action_id"] == expected["action_id"] and observed["submitted_render_frame"] == expected["at_frame"] and observed["expected_conditions_passed"] is True, "action observation")
        metrics = observed["post_terminal_metrics"]
        require(metrics["finite"] and metrics["non_silent"] and metrics["clipped_samples"] == 0 and metrics["sample_count"] == 2 * (expected["deadline_frame"] - observed["post_terminal_frame"]), "post-terminal PCM metrics")
        status = observed["deadline_state"]
        require(status["render_frame"] == expected["deadline_frame"] and status["committed_state"] == name_hash(expected["expected"]["committed_state"]) and not status["pending"] and status["dropped_observations"] == status["stream_fault_count"] == 0, "deadline state")
        if expected["operation"] == "capture":
            require(observed["ticket"] is None and observed["capture_ticket"] is not None and observed["observed_terminal"] == "capture_ready", "capture ticket")
            require(expected["at_frame"] <= observed["capture_frame"] <= expected["deadline_frame"], "capture frame")
            require(observed["post_terminal_frame"] == observed["capture_frame"], "PCM interval is not capture frame")
            require(expected["at_frame"] <= observed["post_terminal_frame"] < expected["deadline_frame"], "empty/out-of-range capture interval")
            windows.append((observed["post_terminal_frame"], expected["deadline_frame"], metrics))
            saved = (root / "resident-state.bin").read_bytes()
            require(len(saved) == observed["snapshot_bytes"] and hashlib.sha256(saved).hexdigest() == observed["snapshot_sha256"], "exact captured bytes")
            continue
        ticket = observed["ticket"]
        require(ticket["request_id"] == expected["expected"]["request_id"], "runtime request ID")
        actual = [r for r in receipts if r["ticket"] == ticket]
        accepted = [r for r in actual if r["event"] == "accepted"]
        terminal = [r for r in actual if r["event"] == "terminal"]
        require(len(accepted) == len(terminal) == 1, "one accepted and one terminal required")
        phase = terminal[0]["phase"]
        require(terminal[0]["terminal"] == "executed" and phase["outcome"] == "executed" and expected["at_frame"] <= phase["effective_frame"] <= expected["deadline_frame"], "executed phase frame")
        require(observed["post_terminal_frame"] == phase["effective_frame"] and expected["at_frame"] <= observed["post_terminal_frame"] < expected["deadline_frame"], "PCM interval is not executed phase frame")
        windows.append((phase["effective_frame"], expected["deadline_frame"], metrics))
        require(observed["accepted_count"] == observed["terminal_count"] == 1, "receipt counters")
        if expected["operation"] == "restore":
            require(observed["restore_phase"] == phase, "restore install receipt")
            saved = (root / "resident-state.bin").read_bytes()
            require(len(saved) == observed["snapshot_bytes"] and hashlib.sha256(saved).hexdigest() == observed["snapshot_sha256"], "restored exact saved bytes")
    schedule = check_schedule(report)
    require(manifest["result"] == report["result"] and manifest["all_requested_gates_verified"] == report["all_requested_gates_verified"], "manifest gate classification")
    with wave.open(str(root / "output.wav"), "rb") as wav:
        require((wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) == (2, 2, 48000, script["total_frames"]), "WAV header/frame count")
        samples = array.array("h", wav.readframes(wav.getnframes()))
    if sys.byteorder != "little":
        samples.byteswap()
    peak, rms = check_pcm_metrics(samples, report["metrics"], "whole WAV")
    for index, (begin, end, metrics) in enumerate(windows):
        require(integer(begin) and integer(end) and 0 <= begin < end <= script["total_frames"], "invalid PCM interval")
        check_pcm_metrics(samples[begin * 2:end * 2], metrics, f"action {index + 1} WAV")
    # Full independent f32-byte verification needs the original float capture,
    # which is intentionally not included in this bounded PCM16 bundle.
    return {"scope": "resident_bundle_integrity", "frames": wav.getnframes(), "wav_peak": peak, "wav_rms": rms, "schedule_coverage": schedule["schedule_coverage"], "result": report["result"], "listed_bytes": total, "full_task020_complete": False}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--script", type=Path)
    parser.add_argument("--bundle", type=Path)
    args = parser.parse_args()
    require(bool(args.script) != bool(args.bundle), "choose exactly one of --script or --bundle")
    if args.script:
        project = tomllib.loads((EXAMPLE / "project.toml").read_text())
        script = validate_script(json.loads(args.script.read_text()), project)
        result = {"scope": "source_script_only_no_runtime_execution", "actions": len(script["actions"]), "frames": script["total_frames"]}
    else:
        result = verify_bundle(args.bundle)
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, TypeError, wave.Error) as exc:
        print(f"resident verification failed: {exc}", file=sys.stderr)
        sys.exit(1)
