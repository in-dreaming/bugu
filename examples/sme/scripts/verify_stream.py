#!/usr/bin/env python3
"""Verify a real stream demo bundle, or check script source without compiling.

No PCM or receipts are generated here. The f32 PCM hash remains an observed
runtime hash; a quantized WAV cannot independently reconstruct those exact bytes.
"""
import argparse
import array
import hashlib
import json
import math
import io
import os
import stat
from contextlib import contextmanager
from pathlib import Path
import re
import sys
import tomllib
import wave
import zlib

EXAMPLE = Path(__file__).resolve().parent.parent
HASH = re.compile(r"^[0-9a-f]{64}$")
MAX_FRAMES = 2_880_000
MAX_OUTPUT = 16 * 1024 * 1024
ROOT = Path(__file__).resolve().parent
RESTORE_TOLERANCE = 0.0001
MAX_TRACE = 7 * 1024 * 1024
MAX_TRACE_LOGICAL = 48 * 1024 * 1024
MAX_TRACE_LINE = 16384


def check_schema(value, schema, label="document", root=None):
    """Small dependency-free validator for the schemas shipped with this demo.

    This deliberately implements only their closed vocabulary. The executable
    checks below additionally bind receipts, PCM, and binary snapshot facts.
    """
    if root is None:
        root = schema
    if "$ref" in schema:
        if schema["$ref"].startswith("#/"):
            target = root
            for part in schema["$ref"][2:].split("/"):
                target = target[int(part)] if isinstance(target, list) else target[part]
            return check_schema(value, target, label, root)
        require(schema["$ref"] == "stream-script-schema-v1.json", "unsupported schema reference")
        return check_schema(value, json.loads((ROOT / schema["$ref"]).read_text()), label)
    if "anyOf" in schema:
        for option in schema["anyOf"]:
            try:
                check_schema(value, option, label, root)
                break
            except ValueError:
                continue
        else:
            raise ValueError(f"{label}: schema alternatives")
    if "const" in schema:
        require(type(value) is type(schema["const"]) and value == schema["const"], f"{label}: schema constant")
    if "enum" in schema:
        require(any(type(value) is type(v) and value == v for v in schema["enum"]), f"{label}: schema enum")
    if "type" in schema:
        types = schema["type"] if isinstance(schema["type"], list) else [schema["type"]]
        checks = {"object": isinstance(value, dict), "array": isinstance(value, list),
                  "integer": integer(value), "number": type(value) in (int, float) and math.isfinite(value),
                  "boolean": type(value) is bool, "null": value is None, "string": isinstance(value, str)}
        require(any(checks[t] for t in types), f"{label}: schema type")
    if isinstance(value, dict):
        missing = set(schema.get("required", [])) - set(value)
        require(not missing, f"{label}: required schema fields {sorted(missing)}")
        properties = schema.get("properties", {})
        extras = set(value) - set(properties)
        if schema.get("additionalProperties") is False:
            require(not extras, f"{label}: unknown schema fields {sorted(extras)}")
        for key, child in value.items():
            if key in properties:
                check_schema(child, properties[key], f"{label}.{key}", root)
            elif isinstance(schema.get("additionalProperties"), dict):
                check_schema(child, schema["additionalProperties"], f"{label}.{key}", root)
    if isinstance(value, list):
        require(len(value) >= schema.get("minItems", 0) and len(value) <= schema.get("maxItems", len(value)), f"{label}: schema array size")
        for index, child in enumerate(value):
            check_schema(child, schema.get("items", {}), f"{label}[{index}]", root)
    if isinstance(value, str):
        require(len(value) >= schema.get("minLength", 0) and len(value) <= schema.get("maxLength", len(value)), f"{label}: schema string length")
        if "pattern" in schema:
            require(re.search(schema["pattern"], value) is not None, f"{label}: schema string pattern")
    if type(value) in (int, float):
        require(math.isfinite(value), f"{label}: nonfinite number")
        require(value >= schema.get("minimum", value) and value <= schema.get("maximum", value), f"{label}: schema numeric range")
        if "multipleOf" in schema:
            require(value % schema["multipleOf"] == 0, f"{label}: schema numeric multiple")
    for child in schema.get("allOf", []):
        check_schema(value, child, label, root)
    if "if" in schema:
        try:
            check_schema(value, schema["if"], label, root)
            branch = "then"
        except ValueError:
            branch = "else"
        check_schema(value, schema.get(branch, {}), label, root)


def validate_schema(value, name):
    check_schema(value, json.loads((ROOT / name).read_text()), name)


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
    validate_schema(script, "stream-script-schema-v1.json")
    required = {"schema", "sample_rate", "quantum_frames", "control_block_frames", "seed", "total_frames", "actions"}
    require(set(script) == required, "script fields")
    require(script["schema"] == "bugu.sme.stream-script/v1", "script version")
    require((script["sample_rate"], script["quantum_frames"], script["control_block_frames"]) == (48000, 256, 256), "script profile")
    require(integer(script["seed"]) and 0 <= script["seed"] < 1 << 64, "seed")
    total = script["total_frames"]
    require(integer(total) and 0 < total <= MAX_FRAMES and total % 256 == 0, "total frame bound")
    require(isinstance(script["actions"], list) and 0 < len(script["actions"]) <= 16, "action bound")
    previous_end = 0
    request = 1
    captured = False
    captured_state = None
    previous_state = None
    states = {v["id"] for v in project["states"]} if project else None
    edges = {(v["from"], v["to"]) for v in project["transitions"]} if project else None
    for index, action in enumerate(script["actions"]):
        require(set(action) <= {"action_id", "at_frame", "deadline_frame", "operation", "state", "expected"} and set(action) >= {"action_id", "at_frame", "deadline_frame", "operation", "expected"}, "action fields")
        require(integer(action["action_id"]) and action["action_id"] == index + 1, "action ID sequence")
        at, deadline = action["at_frame"], action["deadline_frame"]
        require(integer(at) and integer(deadline) and previous_end <= at < deadline <= total and at % 256 == deadline % 256 == 0, "frame ordering")
        op, expected = action["operation"], action["expected"]
        require(op in {"start", "set_state", "capture", "restore", "cancel_restore"}, "unsupported operation")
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
            require(state == action["state"], "requested/expected state mismatch")
            previous_state = action["state"]
        else:
            require(action.get("state") is None, "unexpected state argument")
        if op == "capture":
            require(not captured and expected["request_id"] is None and expected["terminal"] == "capture_ready", "capture contract")
            require(state == previous_state, "capture cannot change state")
            captured = True
            captured_state = state
        else:
            terminal = "rejected_cancelled" if op == "cancel_restore" else "executed"
            require(integer(expected["request_id"]) and expected["request_id"] == request and expected["terminal"] == terminal, "request sequence")
            request += 1
            if op in {"restore", "cancel_restore"}:
                require(captured, "restore before capture")
                require(state == (previous_state if op == "cancel_restore" else captured_state), "restore state contract")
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
    phase_fields = ("context", "asset_generation", "transport_epoch", "plan_id", "phase_id")
    terminals = [r["phase"] for r in report["observed_receipts"] if r["event"] == "terminal" and r["terminal"] == "executed"]
    executed_coverage = paired_coverage = 0
    for phase in terminals:
        require(phase is not None, "successful terminal lacks phase")
        matches = [r for r in executed if all(r[k] == phase[k] for k in phase_fields) and r["executed_frame"] == phase["effective_frame"] and r["result"] == "success"]
        executed_coverage += bool(matches)
        paired_coverage += bool(matches) and all(any(all(p[k] == e[k] for k in identity) and p["planned_frame"] == phase["effective_frame"] for p in planned) for e in matches)
    complete = bool(terminals) and paired_coverage == len(terminals) and bool(executed) and pairs == len(executed) == len(planned)
    coverage = "paired_events_complete" if complete else "paired_events_incomplete" if planned else "executed_events_only" if executed else "no_events"
    actual = {"successful_terminal_phases": len(terminals), "terminal_phases_with_executed_events": executed_coverage, "terminal_phases_with_paired_events": paired_coverage, "planned_execution_pairs": pairs, "schedule_frame_mismatches": mismatches, "schedule_duplicate_identities": duplicates, "observed_planned_commands": len(planned), "observed_executed_commands": len(executed), "executed_command_frame_mismatches": command_mismatches, "schedule_coverage_complete": complete, "schedule_coverage": coverage}
    require(all(report[k] == v for k, v in actual.items()), "schedule summary disagrees with observed events")
    require(mismatches == command_mismatches == 0, "observed planned/executed frame mismatch")
    all_gates = report["stream_execution_passed"] and complete
    result = "failed" if not report["stream_execution_passed"] else "passed" if all_gates else "partial"
    require(report["all_requested_gates_verified"] == all_gates and report["result"] == result, "overall gate classification")
    return actual


def decode_snapshot_header(saved):
    """Decode the public canonical scalar codec, never native struct layout.

    The retained logical Director payload is opaque here; its exact bytes and
    envelope checksum are verified, without claiming fresh-owner replay.
    """
    require(32 < len(saved) <= 160 * 1024 + 2048, "snapshot byte bound")
    body = saved[:-32]
    require(hashlib.sha256(body).digest() == saved[-32:], "snapshot envelope checksum")
    offset = 0

    def number(width):
        nonlocal offset
        require(offset + width <= len(body), "truncated snapshot header")
        value = int.from_bytes(body[offset:offset + width], "little")
        offset += width
        return value

    def optional(width):
        present = number(1)
        require(present in (0, 1), "noncanonical snapshot optional")
        return number(width) if present else None

    h = {key: number(width) for key, width in (
        ("magic", 8), ("version", 2), ("profile_version", 2),
        ("algorithm_version", 2), ("byte_size", 4), ("logical_size", 4),
        ("bank_build_id", 8))}
    h["bank_content_hash"] = [number(1) for _ in range(32)]
    for key in ("profile", "saved_generation", "capture_frame", "capture_gate", "execution_ordinal"):
        h[key] = number(8)
    h["executed_prefix"] = number(1)
    mode = number(1)
    require(mode in (1, 2, 3), "snapshot mode")
    h["mode"] = {1: "ready", 2: "playing", 3: "paused"}[mode]
    for key in ("physical_segment", "cursor", "loop_epoch", "logical_bar"):
        h[key] = number(8)
    h["fill_occurrence"] = optional(1)
    h["physical_path_id"] = number(8)
    h["physical_fill_route"] = optional(8)
    h["entry_count"] = number(1)
    h["source_exit_cue"] = number(8)
    h["fill_route"] = optional(8)
    h["path_id"] = number(8)
    require(h["magic"] == 0x3150435352454D53 and (h["version"], h["profile_version"], h["algorithm_version"]) == (1, 2, 1), "snapshot wire/semantic profile")
    require(h["entry_count"] == h["executed_prefix"] == h["physical_path_id"] == h["source_exit_cue"] == h["path_id"] == 0 and h["fill_occurrence"] is h["physical_fill_route"] is h["fill_route"] is None, "snapshot direct profile includes route/fill")
    require(h["byte_size"] == len(saved) and 0 < h["logical_size"] <= 160 * 1024 and offset + 2 + h["logical_size"] == len(body), "snapshot envelope size")
    require(all(h[k] > 0 for k in ("capture_gate", "execution_ordinal", "saved_generation", "bank_build_id", "profile")), "snapshot capture identity")
    require(h["mode"] == "playing" and h["physical_segment"] > 0, "snapshot physical playback")
    return h


def check_provider(report):
    require(report["provider_stream_count"] == 16 and 0 < report["provider_retained_bytes"] <= report["host_allocator_reservation_bytes"], "provider stream/memory evidence")
    require(report["provider_fail_open_call"] is None, "fault-injected report cannot verify successful bundle")
    require(report["provider_destroyed"] is True and report["worker_pumps"] > 0, "provider cleanup/Worker evidence")
    c = report["provider_counts"]
    require(c["bind_attempts"] == c["binds"] == c["unbind_attempts"] == c["unbound"] == 1, "provider binding cleanup")
    require(c["open_attempts"] == c["opened"] == c["close_attempts"] == c["closed"] == 16 and c["live"] == 0 and c["read_attempts"] > 0, "provider source cleanup")


def check_after_ack(drain):
    require(drain is not None and drain["resident_state_transactions"] == 0 and drain["prepared_stream_windows"] == 4, "restore acknowledgement ownership")
    require(not drain["shutting_down"] and not drain["unloading"] and not drain["worker_active"], "restore acknowledgement state")


def check_restore_pcm(samples, report, capture, restore):
    comparison = report["restore_pcm"]
    require(comparison is not None and comparison["frames"] == 256 and comparison["tolerance"] == RESTORE_TOLERANCE and comparison["passed"] is True, "restore PCM contract")
    begin, restored = comparison["capture_frame"], comparison["restored_frame"]
    require(begin == capture["capture_frame"] == report["snapshot_header"]["capture_frame"] and restored == restore["restore_phase"]["effective_frame"] == restore["post_terminal_frame"], "restore PCM frame binding")
    require(begin + 256 <= capture["deadline_state"]["render_frame"] and restored + 256 <= restore["deadline_state"]["render_frame"] and begin + 256 <= restored, "restore PCM interval bounds")
    error = comparison["max_abs_error"]
    require(type(error) in (int, float) and math.isfinite(error) and 0 <= error <= RESTORE_TOLERANCE, "restore float PCM error")
    before = samples[begin * 2:(begin + 256) * 2]
    after = samples[restored * 2:(restored + 256) * 2]
    require(len(before) == len(after) == 512, "restore PCM sample count")
    wav_error = max(abs(a - b) for a, b in zip(before, after)) / 32767
    quantization = 2 / 32767 + 1e-12
    require(wav_error <= RESTORE_TOLERANCE + quantization, "restore WAV PCM difference")
    require(abs(wav_error - error) <= quantization, "restore float/WAV error mismatch")
    return wav_error


MEMORY_SUM_FIELDS = ("owner_storage_bytes", "compiled_input_bytes", "generation_storage_bytes", "bank_metadata_bytes", "encoded_blob_bytes", "resident_pcm_bytes", "control_state_bytes", "source_storage_bytes", "stream_service_bytes", "stream_native_bytes", "source_continuity_bytes", "borrowed_sound_storage_bytes", "loaded_graph_storage_bytes")


def check_memory(report, script):
    # Match public observedRetainedBytes; owner subsets/host fields are not added.
    ledger = report["runtime_memory_after_load"]
    observations = report["runtime_memory_observations"]
    require(ledger is not None and len(observations) == len(script["actions"]) + 2, "memory observation completeness")
    require(observations[0]["usage"] == ledger and observations[0]["render_frame"] == 0, "post-admission memory identity")
    expected_frames = [0] + [a["at_frame"] for a in script["actions"]] + [script["total_frames"]]
    require([r["render_frame"] for r in observations] == expected_frames, "memory observation frames")
    sums = []
    for observed in observations:
        usage = observed["usage"]
        require(usage["version"] == 1 and usage["worker_allocations_unobserved"] is False and usage["stream_service_bytes"] > 0 and usage["resident_pcm_bytes"] == 0, "memory ledger admission")
        total = sum(usage[k] for k in MEMORY_SUM_FIELDS)
        # Native state is outside the Zig arena; no unlike budgets are added.
        require(total - usage["stream_native_bytes"] <= report["host_allocator_reservation_bytes"], "observed Zig memory exceeds arena")
        sums.append(total)
    require(report["runtime_peak_observed_retained_bytes"] == max(sums), "observed retained memory peak")
    require(report["caller_pcm_capacity_bytes"] == script["total_frames"] * 2 * 4, "caller PCM capacity")
    require(report["caller_pcm_capacity_bytes"] <= report["host_allocator_consumed_at_report_bytes"] <= report["host_allocator_reservation_bytes"], "observed host allocation bound")


# Frozen public Zig types: bare fields are u64; ! is enum, | is union.
# All accepted tags are recursively typed; this is not runtime/replay proof.
TRACE_TYPES = dict(line.split("=", 1) for line in """Input=position:Position payload:InputPayload
Position=accepted_control_frame control_tick input_order
InputPayload=|request:Request worker:Worker device:Device admission:Admission budget:Budget acoustic:Acoustic lifecycle:LLifecycle generation_intent:LGenerationIntent generation_preparation:LGenerationPreparation readiness_snapshot:RObservation acoustic_observation:AObservation runtime_step:RuntimeStep
Request=request_id producer producer_order context payload:RequestPayload
RequestPayload=|set_state:X0 set_parameter:X1 context_boolean:X2 context_integer:X3 context_scalar:X4 context_id:X5 trigger_stinger begin_duck:X6 end_duck seek_cue:X7 seek_frame:X8 pause:void resume:void stop_boundary:void stop_emergency:void
X0=state priority:u8
X1=parameter value_q16:i32
X2=key value:bool
X3=key value:i64
X4=key value_q16:i32
X5=key value
X6=request preset
X7=segment cue
X8=segment frame
Worker=job asset generation transport_epoch operation:WorkerOperation state:Readiness pcm_start pcm_end available_frames channel_count:u16 content_hash:hash readiness_version failure_code:u16 group layer loop_epoch target_cursor realize_frame job_descriptor_hash:hash
WorkerOperation=!prefetch decode seek
Readiness=!not_ready ready failed cancelled
Device=kind:DeviceKind device_epoch next_device_epoch render_frontier submitted_frontier delivered delivery_quality:DeliveryQuality delivery_error flush_start flush_end hardware_tail_known:bool hardware_tail_start hardware_tail_end recovery:RecoveryPolicy result:DeviceResult
DeviceKind=!lost reopen reopen_failed flush observation
DeliveryQuality=!unavailable exact estimated
RecoveryPolicy=!restart_at_bar resume_phase
DeviceResult=!observed success failed
Admission=batch_id content_hash:hash kind:BatchKind gate frame commit_horizon gate_order:u32 disposition:AdmissionDisposition
BatchKind=!commands invalidations stream_visibility
AdmissionDisposition=!admitted late rejected
Budget=kind:PressureKind capacity:u32 available:u32 reservation_id required:u32 admitted:bool
PressureKind=!command receipt completion worker voice resident stream
Acoustic=context parameter value_q16:i32 source_version
LLifecycle=operation_id context producer producer_order expected_transport_epoch payload:LLifecyclePayload
LLifecyclePayload=|initialize:X9 load_bank:LBankResource unload_bank:LBankIdentity start:X10 capture_state:LBankIdentity restore_state:LRestore shutdown:void
X9=mode:LContextMode seed profile profile_hash:hash
LContextMode=!shipping_game authoring offline debug
LBankResource=identity:LBankIdentity byte_size bytes_hash:hash
LBankIdentity=major:u16 minor:u16 build_id generation content_hash:hash
X10=bank:LBankIdentity initial_state
LRestore=snapshot:LSnapshotResource target_bank:LBankIdentity migration:?LMigrationResource reanchor_frontier
LSnapshotResource=schema_version:u16 byte_size bytes_hash:hash bank_build_id bank_generation capture_render_frame
LMigrationResource=identity:LMigrationIdentity byte_size bytes_hash:hash required_capabilities
LMigrationIdentity=schema_version:u16 content_hash:hash from_build_id to_build_id history_policy_id
LGenerationIntent=transaction_id context producer producer_order expected_plan_epoch expected_transport_epoch operation:LGenerationOperation active_bank:LBankIdentity candidate_bank:LBankResource migration:?LMigrationResource policy:LPublishPolicy
LGenerationOperation=!hot_reload rollback
LPublishPolicy=mode:LPublishMode cue:?u64 requested_not_before_frame:?u64
LPublishMode=!next_bar authored_cue metadata_only
LGenerationPreparation=operation_id context job control_epoch transport_epoch kind:LPreparationKind state:Readiness bank:LBankResource migration:?LMigrationResource snapshot:?LSnapshotResource failure_code:u16
LPreparationKind=!load_bank restore_state hot_reload rollback
RObservation=facts:RFacts expected:RProjection
RFacts=context asset generation transport_epoch control_epoch snapshot_version profile profile_hash:hash resident_chunk_first:u32 resident_chunk_count:u32 pcm_start pcm_end available_frames queued_bytes queued_frames backlog_frames backlog_jobs:u32 throughput_pcm_frames_per_second:?u64 measurement_version:u32
RProjection=estimated_ready_frame:?u64 watermark_frames deadline_frame ready:bool
AObservation=schema_version:u16 context asset_generation transport_epoch device_epoch profile parameter input:AInput gpu:ALane cpu:ALane
AInput=!openness room path
ALane=status:AStatus available_frame captured_frame:?u64 source_version:?u64 value_q16:?i32 lost_count:u32
AStatus=!ready unavailable missing nonfinite out_of_range overflow
RuntimeStep=version:u16 profile:RuntimeProfile kind:RuntimeStepKind context frame_count:u32 control_limit:u32 render_call_sequence render_gate next_command_sequence next_request_id
RuntimeProfile=!resident_serial_v1
RuntimeStepKind=!begin control_tick render end
ScheduleEntry=|event:ScheduleRecord transaction:LTransactionRecord planner_candidate:PlannerRecord voice_budget:VoiceBudgetRecord bus:BusEvent layer_automation:LayerAutomationEvent resident_fence:LResidentFenceV1
ScheduleRecord=kind:ScheduleKind context request_id command_id control_tick input_order accepted_control_frame planned_frame executed_frame observed_render_frame effective_frame cancel_requested_frame cancelled_suffix_start:u32 cancelled_suffix_count:u32 state_before:ExecutionState cancellation_scope:CancelScope executed_prefix_count:u32 sequence plan_id phase_id phase_order:u32 plan_epoch transport_epoch asset_generation commit_horizon from_state to_state source_segment fill_segment target_segment cue selector_epoch group layer bus cursor ramp_start ramp_end value_q16:i32 auxiliary_q16:i32 result:Result reason:Reason rule_id selector_id sync:?TransitionSync candidate_priority:u8 candidate_specificity:u32 authored_order:u32
ScheduleKind=!enqueue_observation request_accepted rule_candidate selector_choice plan_prepared planned published acquired executed cancel_requested cancel_effective cancel_too_late prefetch group layer duck sidechain reload rejected partially_executed complete superseded_after_partial
ExecutionState=!none prepared published acquired partially_executed complete cancelled superseded_after_partial
CancelScope=!none all_unexecuted remaining_only
Result=!none success rejected deferred cancelled too_late degraded
Reason=!none invalid_state invalid_handle invalid_bank_version unsupported_capability invalid_music_graph invalid_tempo misaligned_stems transition_not_found target_not_resident voice_budget_exceeded command_queue_full stale_asset_generation stream_underrun unsupported_operation stale_epoch late condition_false lower_priority incomplete minimum_hold cooldown hysteresis selector_exhausted history_excluded zero_weight unsupported_request cue_mismatch incompatible_handoff insufficient_lead readiness_unknown score_lost planner_capacity rule_fallback
TransitionSync=!immediate next_beat next_bar next_matching_cue segment_end authored_exit_cue
LTransactionRecord=operation:LTransactionOperation stage:LTransactionStage context transaction_id sequence accepted_control_frame effective_frame old_bank:?LBankIdentity new_bank:?LBankIdentity old_plan_epoch new_plan_epoch old_transport_epoch new_transport_epoch migration:?LMigrationIdentity policy:?LPublishPolicy snapshot_hash:?hash snapshot_capture_frame plan_id phase_id phase_order:u32 executed_prefix_count:u32 cancelled_suffix_start:u32 cancelled_suffix_count:u32 source_segment fill_segment target_segment cursor result:Result reason:Reason
LTransactionOperation=!initialize load_bank unload_bank start capture_state restore_state shutdown hot_reload rollback
LTransactionStage=!prepare publish_candidate activate commit abort recovery no_op
PlannerRecord=context request_id sequence control_tick input_order accepted_control_frame transport_epoch asset_generation rule_id path_id source_segment readiness_snapshot_version sync:?TransitionSync score:?PlannerScore result:Result reason:Reason score_loser_column:u8
PlannerScore=sync_penalty readiness_penalty authored_rank audible_frame source_cue_id fill_route_id target_cue_id target_segment_id
VoiceBudgetRecord=context transport_epoch asset_generation frame profile profile_hash:hash group layer from_state:VoiceState to_state:VoiceState protection:VoiceProtection authored_priority:u16 audibility_q24:u32 drop_rank:u16 reason:VoiceReason required available sequence control_tick input_order accepted_control_frame
VoiceState=!real virtual releasing stolen
VoiceProtection=!optional stinger dialogue base
VoiceReason=!none below_threshold real_capacity virtual_capacity required_minimum stinger_capacity group_capacity resident_budget stream_budget held late_prepare stale_ticket unrealizable
BusEvent=context transport_epoch asset_generation command_id plan_id plan_epoch phase_id phase_order:u32 sequence planned_frame executed_frame graph_generation graph_hash:hash artifact_generation artifact_hash:hash operation_index:u16 operation_count:u16 operation:BusOperation target:BusTarget object:u32 auxiliary:u32 group layer:u16 value_bits:u32 ramp_frames:u32 duck_id:u32 priority:i16 authored_order:u32 attack_frames:u32 hold_frames:u32 release_frames:u32 result:Result reason:Reason
BusOperation=!install retire target duck_begin duck_end layer_route
BusTarget=!none bus_gain bus_mute channel_gain send_gain effect_gain lowpass_hz effect_bypass compressor_threshold_dbfs compressor_ratio compressor_knee_db compressor_attack_frames compressor_hold_frames compressor_release_frames compressor_makeup_db prepared_route
LayerAutomationEvent=version:u16 operation:LayerAutomationOperation context group stable_layer_id ordinal:u16 program_generation content_hash:hash profile_hash:hash command_id plan_id plan_epoch phase_id phase_order:u32 transport_epoch asset_generation binding_revision planned_frame actual_frame source_start_cursor source_start_loop_epoch elapsed_source_frames source_endpoint duration_domain:u8 duration_numerator duration_denominator endpoint_rounding:u8 gain_bits:u32 final_gain_bits:u32 terminal_reason:u8 release_frontier audible:bool
LayerAutomationOperation=!install terminal rejected_install
LResidentFenceV1=version:u16 context operation_id restore:bool frame gate execution_ordinal executed_prefix_count:u16 segment cursor loop_epoch paused:bool snapshot_hash:hash""".splitlines())


def diagnostics_healthy(state):
    # Intentional retained-prefix consumption conservatively invalidates the
    # legacy replay/observation flag. It cannot hide actual diagnostic loss.
    return (state["diagnostics_complete"] is True and state["trace_counter_exhausted"] is False
            and state["trace_inputs_dropped"] == state["trace_schedule_dropped"] == 0
            and not (state["replay_unsupported"] and state["observation_complete"]))


def check_trace_value(value, kind, path="trace payload"):
    """Exact public wire types; resource and execution semantics stay separate."""
    if kind.startswith("?"):
        if value is not None:
            check_trace_value(value, kind[1:], path)
        return
    if kind in {"bool", "void", "hash"}:
        valid = type(value) is bool if kind == "bool" else value == {} and isinstance(value, dict)
        if kind == "hash":
            try:
                valid = len(value.encode("utf-8")) == 32 if isinstance(value, str) else isinstance(value, list) and len(value) == 32 and all(integer(x) and 0 <= x <= 255 for x in value)
            except UnicodeError:
                valid = False
        require(valid, f"{path}: {kind}")
        return
    if re.fullmatch(r"[ui][0-9]+", kind):
        bits = int(kind[1:])
        low = -(1 << (bits - 1)) if kind[0] == "i" else 0
        require(integer(value) and low <= value < (1 << bits) + low, f"{path}: {kind}")
        return
    description = TRACE_TYPES[kind]
    if description.startswith("!"):
        require(isinstance(value, str) and value in description[1:].split(), f"{path}: enum {kind}")
        return
    union = description.startswith("|")
    fields = dict((token.split(":", 1) + ["u64"])[:2] for token in description.lstrip("|").split())
    require(isinstance(value, dict) and (len(value) == 1 and set(value) <= set(fields) if union else set(value) == set(fields)), f"{path}: {kind} fields")
    for field, child in value.items():
        check_trace_value(child, fields[field], f"{path}.{field}")


def decode_trace(data):
    """Bounded incremental decoding of exactly one checksummed gzip member."""
    require(0 < len(data) <= MAX_TRACE, "compressed trace byte bound")
    decoder = zlib.decompressobj(31)
    output = bytearray()
    cursor = line_bytes = 0
    pending = b""
    try:
        while True:
            if not pending and cursor < len(data):
                pending = data[cursor:cursor + 65536]
                cursor += len(pending)
            part = decoder.decompress(pending, min(65536, MAX_TRACE_LOGICAL + 1 - len(output)))
            pending = decoder.unconsumed_tail
            output.extend(part)
            require(len(output) <= MAX_TRACE_LOGICAL, "trace logical byte bound")
            pieces = part.split(b"\n")
            for piece in pieces[:-1]:
                line_bytes += len(piece) + 1
                require(line_bytes <= MAX_TRACE_LINE, "trace logical line bound")
                line_bytes = 0
            line_bytes += len(pieces[-1])
            require(line_bytes <= MAX_TRACE_LINE, "trace logical line bound")
            if decoder.eof:
                require(not decoder.unused_data and not pending and cursor == len(data), "trace trailing bytes or multiple gzip members")
                break
            require(part or pending or cursor < len(data), "trace truncated gzip member")
    except zlib.error as exc:
        raise ValueError("trace gzip checksum/format") from exc
    return bytes(output)


def check_retained_trace(data, report):
    """Validate actual retained order, not reconstruct a ReplayInputV2 run."""
    require(0 < len(data) <= MAX_TRACE_LOGICAL and data.endswith(b"\n"), "trace byte/newline bound")
    lines = data[:-1].split(b"\n")
    require(lines[0] == b'{"schema":"bugu.sme.retained-trace/v1"}', "trace header")
    counts = {"input": 0, "schedule": 0}
    maxima = dict(counts)
    batches = index = 0
    previous_position = None
    events = []
    input_tags = set("request worker device admission budget acoustic lifecycle generation_intent generation_preparation readiness_snapshot acoustic_observation runtime_step".split())
    schedule_tags = set("event transaction planner_candidate voice_budget bus layer_automation resident_fence".split())
    projection = set("context command_id kind request_id plan_id phase_id transport_epoch asset_generation planned_frame executed_frame observed_render_frame effective_frame target_segment result reason".split())

    def uint(value):
        return integer(value) and 0 <= value < 1 << 64

    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, "trace duplicate JSON field")
            result[key] = value
        return result

    def read():
        nonlocal index
        index += 1
        require(index < len(lines), "trace truncated batch")
        value = json.loads(lines[index], object_pairs_hook=unique)
        require(isinstance(value, dict), "trace line object")
        return value

    while index + 1 < len(lines):
        batch = read()
        require(set(batch) == {"kind", "input_begin", "input_count", "schedule_begin", "schedule_count"} and batch["kind"] == "batch", "trace batch header required")
        require(all(uint(batch[k]) for k in batch if k != "kind"), "trace batch integers")
        require(batch["input_count"] + batch["schedule_count"] > 0, "trace empty batch")
        batches += 1
        for kind, tags in (("input", input_tags), ("schedule", schedule_tags)):
            size = batch[kind + "_count"]
            require(batch[kind + "_begin"] == counts[kind] and size <= 4096, "trace batch continuity/capacity")
            maxima[kind] = max(maxima[kind], size)
            for _ in range(size):
                row = read()
                require(set(row) == {"kind", "ordinal", "record"} and row["kind"] == kind and uint(row["ordinal"]) and row["ordinal"] == counts[kind], "trace row kind/ordinal continuity")
                counts[kind] += 1
                record = row["record"]
                require(isinstance(record, dict), "trace public record object")
                if kind == "input":
                    require(set(record) == {"position", "payload"}, "trace input public shape")
                    position = record["position"]
                    require(isinstance(position, dict) and set(position) == {"accepted_control_frame", "control_tick", "input_order"} and all(uint(v) for v in position.values()), "trace input position")
                    current = (position["control_tick"], position["input_order"], position["accepted_control_frame"])
                    require(previous_position is None or (current[:2] > previous_position[:2] and current[2] >= previous_position[2]), "trace input canonical order")
                    previous_position = current
                    record = record["payload"]
                require(isinstance(record, dict) and len(record) == 1 and set(record) <= tags, "trace public union tag")
                tag, payload = next(iter(record.items()))
                check_trace_value(record, "InputPayload" if kind == "input" else "ScheduleEntry")
                if kind == "schedule" and tag == "event":
                    if payload["kind"] in {"planned", "executed", "rejected"}:
                        events.append({k: payload[k] for k in projection})
    require(counts["input"] > 4096 and counts["schedule"] > 0, "trace must exceed original retained input capacity")
    facts = report["trace"]
    require(facts["input_records"] == counts["input"] and facts["schedule_records"] == counts["schedule"], "trace actual record counts")
    require(facts["max_input_batch"] == maxima["input"] and facts["max_schedule_batch"] == maxima["schedule"] and facts["drain_calls"] >= batches, "trace measured batch summary")
    require(all(integer(facts[k]) and 1 <= facts[k] <= 512 for k in ("input_record_bytes", "schedule_record_bytes")), "trace public record size")
    require(facts["copy_buffer_bytes"] == 4096 * (facts["input_record_bytes"] + facts["schedule_record_bytes"]) and facts["buffer_capacity_bytes"] == MAX_TRACE, "trace copy/buffer allocation")
    require(integer(facts["compressor_bytes"]) and 0 < facts["compressor_bytes"] <= 1024 * 1024 and facts["compressor_history_bytes"] == 65536 and facts["serialization_scratch_bytes"] == MAX_TRACE_LINE, "trace compressor allocation")
    require(report["host_allocator_consumed_at_report_bytes"] >= report["caller_pcm_capacity_bytes"] + sum(facts[k] for k in ("copy_buffer_bytes", "buffer_capacity_bytes", "compressor_bytes", "compressor_history_bytes", "serialization_scratch_bytes")), "trace host allocation bound")
    require(facts["serialized_bytes"] == len(data), "trace buffer/serialized bytes")
    require(facts["inputs_dropped"] == facts["schedule_dropped"] == 0 and facts["counter_exhausted"] is False, "trace loss/counter exhaustion")
    # Schedule entries are mixed producer observations, not a globally sorted
    # timeline. Exact projected order is bound to the independent report array.
    require(events == report["observed_schedule"], "trace event projection/order differs from report")
    return counts


def check_final_state(report, script):
    require(report["final_validation_passed"] is True, "final validation not passed")
    final = report["final_state"]
    last_action = script["actions"][-1]
    last = report["observed_actions"][-1]["deadline_state"]
    require(final is not None, "final state absent")
    require(final["render_frame"] == script["total_frames"] and final["state"] == "playing" and final["committed_state"] == name_hash(last_action["expected"]["committed_state"]), "final state frame/state")
    require(final["committed_segment"] > 0 and final["committed_segment"] == last["committed_segment"] == final["rendering_segment"] and final["transport_epoch"] == last["transport_epoch"], "final state segment/epoch")
    require(final["pending"] is False and diagnostics_healthy(final) and final["dropped_observations"] == final["stream_fault_count"] == 0, "final state health")
    tail = report["tail_pcm"]
    require(tail is not None and tail["begin_frame"] == last_action["deadline_frame"] and tail["end_frame"] == script["total_frames"], "tail PCM frame binding")
    metrics = tail["metrics"]
    require(metrics["sample_count"] == 2 * (tail["end_frame"] - tail["begin_frame"]), "tail PCM sample count")
    require(metrics["finite"] is True and metrics["clipped_samples"] == 0, "tail PCM finite/unclipped")
    if tail["end_frame"] > tail["begin_frame"]:
        require(metrics["non_silent"] is True, "tail PCM silent")
    else:
        require(metrics["sample_count"] == metrics["peak"] == metrics["rms"] == metrics["clipped_samples"] == metrics["nonzero_samples"] == 0 and metrics["non_silent"] is False, "empty tail PCM metrics")
    return tail


@contextmanager
def bundle_directory(path):
    raw = os.fspath(path)
    require(raw and "\\" not in raw and "\0" not in raw, "unsafe bundle path")
    absolute = raw.startswith("/")
    parts = raw.split("/")[1:] if absolute else raw.split("/")
    require(all(p not in ("", ".", "..") for p in parts), "unsafe bundle path component")
    require(hasattr(os, "O_NOFOLLOW") and hasattr(os, "O_DIRECTORY"), "bundle verification requires no-follow directory support")
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    fd = os.open("/" if absolute else ".", flags)
    try:
        for part in parts:
            child = os.open(part, flags, dir_fd=fd)
            os.close(fd)
            fd = child
        yield fd
    finally:
        os.close(fd)


def read_regular_at(directory, name, limit):
    require(name and "/" not in name and "\\" not in name and name not in (".", ".."), "unsafe artifact leaf")
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    try:
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode), "artifact must be regular")
        require(0 <= info.st_size <= limit, "artifact exceeds admitted byte limit")
        data = bytearray()
        while len(data) <= limit:
            chunk = os.read(fd, min(65536, limit + 1 - len(data)))
            if not chunk:
                break
            data.extend(chunk)
        require(len(data) == info.st_size and len(data) <= limit, "artifact size changed or exceeds byte limit")
        return bytes(data)
    finally:
        os.close(fd)


def admit_bundle(root):
    limits = {"input-script.json": 65536, "stream-state.bin": 160 * 1024 + 2048,
              "report.json": 256 * 1024, "output.wav": MAX_FRAMES * 4 + 44, "trace.jsonl.gz": MAX_TRACE}
    with bundle_directory(root) as directory:
        manifest_bytes = read_regular_at(directory, "artifacts.json", 8192)
        manifest = json.loads(manifest_bytes)
        validate_schema(manifest, "stream-artifacts-schema-v2.json")
        records = manifest["files"]
        require(len(records) == len(limits) and {r["name"] for r in records} == set(limits), "artifact inventory")
        names = set()
        with os.scandir(directory) as entries:
            for entry in entries:
                names.add(entry.name)
                require(len(names) <= 6, "unlisted output")
        require(names == set(limits) | {"artifacts.json"}, "unlisted output")
        total = sum(r["bytes"] for r in records)
        require(total == manifest["listed_bytes"] and total + len(manifest_bytes) <= MAX_OUTPUT and manifest["output_budget_bytes"] == MAX_OUTPUT, "output budget")
        data = {}
        for record in records:
            name = record["name"]
            require(record["bytes"] <= limits[name], "artifact declared byte limit")
            content = read_regular_at(directory, name, record["bytes"])
            require(len(content) == record["bytes"] and hashlib.sha256(content).hexdigest() == record["sha256"], "artifact bytes/hash")
            data[name] = content
        return manifest, data, total


def verify_bundle(root):
    manifest, data, total = admit_bundle(root)
    require(manifest["schema"] == "bugu.sme.stream-artifacts/v2", "artifact manifest version")
    require(manifest["stream_execution_passed"] is True, "runtime reported failure")
    records = manifest["files"]
    report = json.loads(data["report.json"])
    validate_schema(report, "stream-report-schema-v2.json")
    require(report["artifacts"] == [r for r in records if r["name"] != "report.json"], "report artifact inventory disagrees")
    script_bytes = data["input-script.json"]
    script = validate_script(json.loads(script_bytes))
    require(report["schema"] == "bugu.sme.stream-report/v2" and report["scope"] == "authored_stream_offline_intermediate", "report version/scope")
    require(report["stream_execution_passed"] is True and report["error_name"] is None and report["cleanup_error"] is None and report["load_failure"] is None, "failed report")
    for flag in ("full_task020_complete", "device_verified", "complete_replay_recording", "fresh_owner_replay_verified", "full_streaming", "full_save_restore", "full_replay"):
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
    check_provider(report)
    for field in ("bank_sha256", "bank_content_sha256", "pcm_float32le_sha256"):
        require(HASH.fullmatch(report[field]) is not None, "invalid hash")
    receipts = report["observed_receipts"]
    require(len(receipts) <= 64 and len(report["observed_actions"]) == len(script["actions"]), "observation budget")
    require(len(receipts) == 2 * sum(a["operation"] != "capture" for a in script["actions"]), "receipt inventory")
    saved = data["stream-state.bin"]
    header = decode_snapshot_header(saved)
    require(report["snapshot_header"] == header, "snapshot header differs from saved bytes")
    require(bytes(header["bank_content_hash"]).hex() == report["bank_content_sha256"], "snapshot bank content identity")
    capture_observation = restore_observation = None
    windows = []
    for expected, observed in zip(script["actions"], report["observed_actions"]):
        require(observed["action_id"] == expected["action_id"] and observed["submitted_render_frame"] == expected["at_frame"] and observed["expected_conditions_passed"] is True, "action observation")
        metrics = observed["post_terminal_metrics"]
        require(integer(observed["post_terminal_frame"]) and expected["at_frame"] <= observed["post_terminal_frame"] < expected["deadline_frame"], "post-terminal frame bounds")
        require(metrics["finite"] and metrics["non_silent"] and metrics["clipped_samples"] == 0 and metrics["sample_count"] == 2 * (expected["deadline_frame"] - observed["post_terminal_frame"]), "post-terminal PCM metrics")
        status = observed["deadline_state"]
        require(status["render_frame"] == expected["deadline_frame"] and status["committed_state"] == name_hash(expected["expected"]["committed_state"]) and status["state"] == "playing" and status["committed_segment"] > 0 and status["rendering_segment"] == status["committed_segment"] and not status["pending"] and diagnostics_healthy(status) and status["dropped_observations"] == status["stream_fault_count"] == 0, "deadline state")
        if expected["operation"] == "capture":
            require(observed["ticket"] is None and observed["capture_ticket"] is not None and observed["observed_terminal"] == "capture_ready", "capture ticket")
            require(observed["accepted_count"] == observed["terminal_count"] == 0 and observed["failure"] is None, "capture is not request receipt")
            require(observed["capture_frame"] == header["capture_frame"], "snapshot capture frame binding")
            require(expected["at_frame"] <= observed["capture_frame"] <= expected["deadline_frame"], "capture frame")
            require(observed["post_terminal_frame"] == observed["capture_frame"], "PCM interval is not capture frame")
            require(expected["at_frame"] <= observed["post_terminal_frame"] < expected["deadline_frame"], "empty/out-of-range capture interval")
            windows.append((observed["post_terminal_frame"], expected["deadline_frame"], metrics))
            saved = data["stream-state.bin"]
            require(len(saved) == observed["snapshot_bytes"] and hashlib.sha256(saved).hexdigest() == observed["snapshot_sha256"], "exact captured bytes")
            require(observed["cancel_requested_render_frame"] is observed["drain_before_cancel"] is observed["drain_after_ack"] is observed["restore_phase"] is None, "capture has restore facts")
            capture_observation = observed
            continue
        ticket = observed["ticket"]
        require(ticket is not None and observed["capture_ticket"] is None, "request ticket")
        require(ticket["request_id"] == expected["expected"]["request_id"], "runtime request ID")
        actual = [r for r in receipts if r["ticket"] == ticket]
        accepted = [r for r in actual if r["event"] == "accepted"]
        terminal = [r for r in actual if r["event"] == "terminal"]
        require(len(accepted) == len(terminal) == 1, "one accepted and one terminal required")
        require(receipts.index(accepted[0]) < receipts.index(terminal[0]), "terminal precedes accepted receipt")
        require(expected["at_frame"] <= accepted[0]["accepted_render_frame"] <= accepted[0]["collected_render_frame"] <= terminal[0]["collected_render_frame"] <= expected["deadline_frame"], "receipt frame ordering")
        require(accepted[0]["terminal"] is accepted[0]["failure"] is accepted[0]["phase"] is None, "accepted receipt has terminal facts")
        require(observed["accepted_count"] == observed["terminal_count"] == 1, "receipt counters")
        phase = terminal[0]["phase"]
        if expected["operation"] in {"restore", "cancel_restore"}:
            require(len(saved) == observed["snapshot_bytes"] and hashlib.sha256(saved).hexdigest() == observed["snapshot_sha256"], "restored exact saved bytes")
            check_after_ack(observed["drain_after_ack"])
        if expected["operation"] == "cancel_restore":
            require(terminal[0]["terminal"] == observed["observed_terminal"] == "rejected" and terminal[0]["failure"] == observed["failure"] == "cancelled", "cancellation terminal/failure")
            require(phase is None and observed["restore_phase"] is None, "cancelled restore fabricated phase")
            require(observed["post_terminal_frame"] == terminal[0]["collected_render_frame"], "PCM interval is not cancellation collected frame")
            cancellation_frame = observed["cancel_requested_render_frame"]
            require(integer(cancellation_frame) and accepted[0]["collected_render_frame"] <= cancellation_frame <= terminal[0]["collected_render_frame"], "cancellation request frame binding")
            drain = observed["drain_before_cancel"]
            require(drain is not None and drain["resident_state_transactions"] == 1 and drain["prepared_stream_windows"] > 4 and not drain["worker_active"], "cancellation lacks prepared transaction")
            windows.append((observed["post_terminal_frame"], expected["deadline_frame"], metrics))
            continue
        require(observed["cancel_requested_render_frame"] is observed["drain_before_cancel"] is None, "unexpected cancellation facts")
        require(observed["observed_terminal"] == "executed" and observed["failure"] is terminal[0]["failure"] is None, "executed action terminal/failure")
        require(phase is not None, "executed phase absent")
        require(terminal[0]["terminal"] == "executed" and phase["outcome"] == "executed" and expected["at_frame"] <= phase["effective_frame"] <= expected["deadline_frame"], "executed phase frame")
        require(observed["post_terminal_frame"] == phase["effective_frame"] and expected["at_frame"] <= observed["post_terminal_frame"] < expected["deadline_frame"], "PCM interval is not executed phase frame")
        windows.append((phase["effective_frame"], expected["deadline_frame"], metrics))
        if expected["operation"] == "restore":
            require(observed["restore_phase"] == phase, "restore install receipt")
            restore_observation = observed
        else:
            require(observed["drain_after_ack"] is observed["restore_phase"] is None, "non-restore has restore facts")
    require(capture_observation is not None and restore_observation is not None, "successful bundle needs capture and restore evidence")
    check_memory(report, script)
    tail = check_final_state(report, script)
    schedule = check_schedule(report)
    require(report["trace"]["compressed_bytes"] == len(data["trace.jsonl.gz"]), "trace compressed byte summary")
    trace_counts = check_retained_trace(decode_trace(data["trace.jsonl.gz"]), report)
    require(manifest["result"] == report["result"] and manifest["all_requested_gates_verified"] == report["all_requested_gates_verified"], "manifest gate classification")
    with wave.open(io.BytesIO(data["output.wav"]), "rb") as wav:
        require((wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) == (2, 2, 48000, script["total_frames"]), "WAV header/frame count")
        samples = array.array("h", wav.readframes(wav.getnframes()))
    if sys.byteorder != "little":
        samples.byteswap()
    peak, rms = check_pcm_metrics(samples, report["metrics"], "whole WAV")
    for index, (begin, end, metrics) in enumerate(windows):
        require(integer(begin) and integer(end) and 0 <= begin < end <= script["total_frames"], "invalid PCM interval")
        check_pcm_metrics(samples[begin * 2:end * 2], metrics, f"action {index + 1} WAV")
    if tail["end_frame"] > tail["begin_frame"]:
        check_pcm_metrics(samples[tail["begin_frame"] * 2:tail["end_frame"] * 2], tail["metrics"], "tail WAV")
    restored_wav_error = check_restore_pcm(samples, report, capture_observation, restore_observation)
    # Full independent f32-byte verification needs the original float capture,
    # which is intentionally not included in this bounded PCM16 bundle.
    return {"scope": "stream_bundle_integrity", "frames": wav.getnframes(), "wav_peak": peak, "wav_rms": rms, "restore_wav_max_abs_error": restored_wav_error, "snapshot_profile": "stream_direct_v1", "schedule_coverage": schedule["schedule_coverage"], "trace_records": trace_counts, "result": report["result"], "listed_bytes": total, "full_streaming": False, "full_save_restore": False, "full_task020_complete": False}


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
        print(f"stream verification failed: {exc}", file=sys.stderr)
        sys.exit(1)
