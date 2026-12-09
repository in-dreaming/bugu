#!/usr/bin/env python3
"""Restricted, test-backed four-stem offline capture/replay launcher.

SERIAL remains the default; bounded paired-host recipes require explicit opt-in.

Python standard library only. Inputs, executable and parent directories must be
trusted and exclusively owned throughout execution. Hashes detect mismatches;
they do not authenticate files or defend against concurrent path replacement.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys


PROFILE = "sme-semantic-serial-cli-v1"
ENGINE_PROFILE = "serial-independent-process-v2"
TRANSITION_RECIPE = "original-cue-transition"
TRANSITION_PROFILE = "serial-original-cue-transition-v1"
PAIRED_RECIPE = "paired-stable-loop"
PAIRED_TRANSITION_RECIPE = "paired-original-cue-transition"
PAIRED_CONTRACTS = {
    PAIRED_RECIPE: ("paired-stable-loop-v1", 3, 40_814),
    PAIRED_TRANSITION_RECIPE: ("paired-original-cue-transition-v1", 4, 676_816),
}
PAIRED_FIELDS = ("paired_operations", "wrapper_interval_overlaps", "canonical_sequential_replay")
PAIRED_TRANSITION_FIELDS = ("paired_quantum_max", "waiting_transition_may_be_all_serial",
                            "target_pairs_only_when_admitted", "whole_source_cue_interval_paired",
                            "test_only_first_pair_hook_is_not_rt_timing_evidence", "verified_pair_counts")
MANIFEST = "serial-cli-manifest-v1.json"
RESULT = "independent-process-result-v1.jsonl"
RECIPES = {"ten-seconds": 480_000, "short": 16_384, TRANSITION_RECIPE: 400_384,
           PAIRED_RECIPE: 16_384, PAIRED_TRANSITION_RECIPE: 400_384}
LOOP_FRAMES = 384_000
TRANSITION_TARGET_FRAMES = 16_384
DEFAULT_RUNNER = Path(__file__).resolve().parents[1] / "zig-out/bin/sme-semantic-serial-runner"


class InvalidRun(Exception):
    pass


def regular_file(path):
    if not stat.S_ISREG(path.lstat().st_mode):
        raise InvalidRun(f"Expected a regular file, not a symlink or special file: {path}")


def digest(path):
    regular_file(path)
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(64 * 1024), b""):
            result.update(block)
    return result.hexdigest()


def read_json(path):
    regular_file(path)
    with path.open("rb") as stream:
        data = stream.read(16 * 1024 + 1)
    if len(data) > 16 * 1024:
        raise InvalidRun(f"Metadata exceeds 16 KiB: {path}")
    result = json.loads(data)
    if not isinstance(result, dict):
        raise InvalidRun(f"Expected an object: {path}")
    return result


def same_json(actual, expected):
    """JSON equality without Python's bool/int or int/float equivalence."""
    if type(actual) is not type(expected):
        return False
    if isinstance(expected, dict):
        return actual.keys() == expected.keys() and all(same_json(actual[key], value) for key, value in expected.items())
    if isinstance(expected, list):
        return len(actual) == len(expected) and all(same_json(a, b) for a, b in zip(actual, expected))
    return actual == expected


def expect_fields(actual, expected, path):
    if not isinstance(actual, dict):
        raise InvalidRun(f"Missing or invalid successful engine result field: {path}")
    for key, value in expected.items():
        if not same_json(actual.get(key), value):
            raise InvalidRun(f"Missing or invalid successful engine result field: {path}.{key}")


def proof_object(value, keys, path):
    if not isinstance(value, dict) or value.keys() != set(keys):
        raise InvalidRun(f"Missing or invalid successful engine result field: {path}")
    return value


def proof_uint(value, path, minimum=0, maximum=(1 << 64) - 1):
    if type(value) is not int or not minimum <= value <= maximum:
        raise InvalidRun(f"Missing or invalid successful engine result field: {path}")
    return value


def fixture_id(name):
    # The fixed authored fixture uses music.ids.hashName (64-bit FNV-1a).
    value = 14695981039346656037
    for byte in name.encode("utf-8"):
        value = ((value ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return value


def validate_transition(proof):
    path = "verified_transition"
    proof_object(proof, ("source", "target", "rejected_request", "transition_request", "phase",
                         "old_streams_closed", "clock_anchor_render", "clock_elapsed"), path)
    expect_fields(proof, {"old_streams_closed": True, "clock_elapsed": TRANSITION_TARGET_FRAMES}, path)

    def handle(value, where):
        proof_object(value, ("index", "generation"), where)
        return (proof_uint(value["index"], where + ".index", maximum=65535),
                proof_uint(value["generation"], where + ".generation", minimum=1))

    groups = []
    streams = []
    for stage, name, frames in (("source", "explore", LOOP_FRAMES),
                                ("target", "tension", TRANSITION_TARGET_FRAMES)):
        where = path + "." + stage
        group = proof_object(proof[stage], ("group", "segment", "start_frame", "rendered_frames", "cursor",
                                          "loop_epoch", "streams", "assets", "per_source", "transport_epoch",
                                          "device_epoch"), where)
        expect_fields(group, {
            "segment": fixture_id(name + "-loop"),
            "rendered_frames": frames, "per_source": [frames] * 4,
            "cursor": frames % LOOP_FRAMES, "loop_epoch": frames // LOOP_FRAMES,
            "assets": [fixture_id(name + "-" + stem) for stem in ("harmony", "bass", "motif", "percussion")],
        }, where)
        start = proof_uint(group["start_frame"], where + ".start_frame", maximum=(1 << 64) - 1 - frames)
        if start % 64:
            raise InvalidRun(f"Invalid quantum alignment: {where}.start_frame")
        for field in ("transport_epoch", "device_epoch"):
            proof_uint(group[field], where + "." + field, minimum=1)
        groups.append(handle(group["group"], where + ".group"))
        values = group["streams"]
        if not isinstance(values, list) or len(values) != 4:
            raise InvalidRun(f"Missing or invalid successful engine result field: {where}.streams")
        identities = [handle(value, f"{where}.streams[{index}]") for index, value in enumerate(values)]
        if len({index for index, generation in identities}) != 4:
            raise InvalidRun(f"Repeated stream slot: {where}.streams")
        streams.append(identities)
    if groups[0] == groups[1]:
        raise InvalidRun("Source and target group identities alias in verified_transition")
    if {generation for index, generation in streams[0]} & {generation for index, generation in streams[1]}:
        raise InvalidRun("Source and target stream generations alias in verified_transition")

    source, target = proof["source"], proof["target"]
    # Start admission is bounded by the runner's 128 startup quanta. The exact
    # start frame and allocated handles are observations, not hard-coded samples.
    proof_uint(source["start_frame"], path + ".source.start_frame", maximum=128 * 64)
    exit_frame = source["start_frame"] + LOOP_FRAMES
    expect_fields(target, {"start_frame": exit_frame, "transport_epoch": source["transport_epoch"],
                           "device_epoch": source["device_epoch"]}, path + ".target")
    expect_fields(proof, {"clock_anchor_render": exit_frame}, path)
    # Fresh start consumes ticket 1; the synchronous rejected start must not
    # consume a ticket before the rejected set_state (2) and valid transition (3).
    expect_fields(proof, {"rejected_request": 2, "transition_request": 3}, path)
    phase = proof_object(proof["phase"], ("token", "outcome", "effective_frame"), path + ".phase")
    expect_fields(phase, {"outcome": "executed", "effective_frame": exit_frame}, path + ".phase")
    token = proof_object(phase["token"], ("context", "transport_epoch", "plan_id", "plan_epoch", "phase_id",
                                         "asset_generation"), path + ".phase.token")
    for field, value in token.items():
        proof_uint(value, path + ".phase.token." + field, minimum=1)
    expect_fields(token, {"transport_epoch": source["transport_epoch"]}, path + ".phase.token")


def validate_paired(result, mode, recipe):
    pairs = proof_uint(result.get("paired_operations"), "result.paired_operations", minimum=1,
                       maximum=PAIRED_CONTRACTS[recipe][2])
    proof_uint(result.get("wrapper_interval_overlaps"), "result.wrapper_interval_overlaps",
               minimum=1 if mode == "capture" else 0, maximum=pairs if mode == "capture" else 0)
    expect_fields(result, {"canonical_sequential_replay": mode == "replay"}, "result")
    if recipe == PAIRED_TRANSITION_RECIPE:
        expect_fields(result, {"paired_quantum_max": 32, "waiting_transition_may_be_all_serial": True,
                               "target_pairs_only_when_admitted": True, "whole_source_cue_interval_paired": False,
                               "test_only_first_pair_hook_is_not_rt_timing_evidence": True}, "result")
        path = "verified_pair_counts"
        counts = proof_object(result.get(path), ("source_pairs_before_transition_request", "target_stable_pairs"), path)
        source = proof_uint(counts["source_pairs_before_transition_request"],
                            path + ".source_pairs_before_transition_request", minimum=1, maximum=pairs)
        target = proof_uint(counts["target_stable_pairs"], path + ".target_stable_pairs", maximum=pairs)
        if source + target != pairs:
            raise InvalidRun("verified_pair_counts sum differs from paired_operations")


def validate_result(result, mode, recipe):
    frames = RECIPES[recipe]
    transition = recipe in (TRANSITION_RECIPE, PAIRED_TRANSITION_RECIPE)
    paired = recipe in PAIRED_CONTRACTS
    expected = {
        "profile": TRANSITION_PROFILE if transition else ENGINE_PROFILE,
        "mode": mode,
        "public_complete": False,
        "diagnostic_raw_order_and_worker_files": False,
        "replay_completed": mode == "replay",
        "requested_target_frames": frames,
    }
    if paired:
        profile, macro_version, operation_limit = PAIRED_CONTRACTS[recipe]
        expected.update({"profile": profile, "recipe": recipe, "macro_version": macro_version,
                         "operation_limit": operation_limit})
    elif transition:
        expected.update({"recipe": TRANSITION_RECIPE, "macro_version": 2, "operation_limit": 345_248})
    if not transition:
        expected["verified_consumption"] = {
            "per_source": [frames] * 4,
            "cursor": frames % LOOP_FRAMES,
            "loop_epoch": frames // LOOP_FRAMES,
        }
    expect_fields(result, expected, "result")
    # Older SERIAL stable-loop results omit recipe. Do not let a mismatched
    # explicit recipe or paired-only evidence masquerade as one of those runs.
    if "recipe" in result:
        expect_fields(result, {"recipe": recipe}, "result")
    forbidden = () if paired else PAIRED_FIELDS
    if recipe != PAIRED_TRANSITION_RECIPE:
        forbidden += PAIRED_TRANSITION_FIELDS
    for field in forbidden:
        if field in result:
            raise InvalidRun(f"Unexpected proof for recipe {recipe}: {field}")
    other_proof = "verified_consumption" if transition else "verified_transition"
    if other_proof in result:
        raise InvalidRun(f"Unexpected proof for recipe {recipe}: {other_proof}")
    if transition:
        validate_transition(result.get("verified_transition"))
    if paired:
        validate_paired(result, mode, recipe)
    identity = result.get("source_contract_sha256")
    if not isinstance(identity, str) or len(identity) != 64 or any(c not in "0123456789abcdef" for c in identity):
        raise InvalidRun("Missing or invalid source-contract SHA256")
    return result


def run(args):
    # Refuse special files before resolve/open. A selected executable is trusted
    # code, not input data. Keep it immutable for the complete command lifetime.
    runner = Path(os.path.abspath(args.runner))
    regular_file(runner)
    runner = runner.resolve(strict=True)
    if not os.access(runner, os.X_OK):
        raise InvalidRun(f"Runner is not executable: {runner}")
    runner_sha256 = digest(runner)
    original = None
    source_identity = None
    captured_proofs = {}
    if args.command == "replay":
        original = Path(args.input).resolve(strict=True)
        captured = read_json(original / MANIFEST)
        if captured.get("profile") != PROFILE or captured.get("mode") != "capture":
            raise InvalidRun("Input is not a successful capture from this launcher")
        recipe = captured.get("recipe")
        if not isinstance(recipe, str) or recipe not in RECIPES:
            raise InvalidRun("Capture names an unsupported recipe")
        if captured.get("runner_sha256") != runner_sha256:
            raise InvalidRun("Runner SHA256 differs from capture; replay needs the identical executable bytes")
        capture_result = validate_result(read_json(original / "data" / RESULT), "capture", recipe)
        if not same_json(captured.get("engine_result"), capture_result):
            raise InvalidRun("Capture manifest disagrees with its engine result")
        source_identity = capture_result["source_contract_sha256"]
        proof_fields = ("verified_transition",)
        if recipe in PAIRED_CONTRACTS:
            proof_fields += ("verified_consumption", "paired_operations", "verified_pair_counts")
        captured_proofs = {key: capture_result[key] for key in proof_fields if key in capture_result}
    else:
        recipe = args.recipe
    frames = RECIPES[recipe]

    # mkdir is the exclusive admission operation, including dangling symlinks.
    # The engine creates a fresh data/ directory beneath this owned directory.
    output = Path(os.path.abspath(args.output))
    parent = output.parent.resolve(strict=True)
    output = parent / output.name
    output.mkdir(mode=0o700)
    environment = {key: value for key, value in os.environ.items()
                   if not key.startswith("SME_SEMANTIC_SERIAL_")}
    environment.update({"SME_SEMANTIC_SERIAL_MODE": args.command,
                        "SME_SEMANTIC_SERIAL_DIR": str(output / "data"),
                        "SME_SEMANTIC_SERIAL_FRAMES": str(frames)})
    if original is not None:
        environment["SME_SEMANTIC_SERIAL_INPUT"] = str(original / "data")
    if recipe == TRANSITION_RECIPE or recipe in PAIRED_CONTRACTS:
        environment["SME_SEMANTIC_SERIAL_RECIPE"] = recipe
    if recipe in (TRANSITION_RECIPE, PAIRED_TRANSITION_RECIPE):
        duration = f"{LOOP_FRAMES} source + {TRANSITION_TARGET_FRAMES} target successful consumes per stem"
    else:
        duration = f"{frames} successful consumes per stem"
    profile = "bounded paired offline-host profile; no RT/device claim" if recipe in PAIRED_CONTRACTS else "SERIAL profile"
    print(f"{args.command}: {recipe}, {duration}; test-backed {profile}", flush=True)
    completed = subprocess.run([str(runner)], env=environment, check=False)
    if completed.returncode != 0:
        print(f"Runner failed ({completed.returncode}); incomplete output retained: {output}", file=sys.stderr)
        # Ordinary statuses pass through unchanged; signal exits use the usual
        # shell representation 128 + signal number.
        return completed.returncode if completed.returncode > 0 else 128 - completed.returncode
    if digest(runner) != runner_sha256:
        raise InvalidRun("Runner changed during execution; no successful launcher manifest written")
    result = validate_result(read_json(output / "data" / RESULT), args.command, recipe)
    if source_identity is not None and result["source_contract_sha256"] != source_identity:
        raise InvalidRun("Replay source-contract identity differs from capture")
    for field, captured_proof in captured_proofs.items():
        if not same_json(result.get(field), captured_proof):
            raise InvalidRun(f"Replay {field} differs from capture")
    manifest = {"profile": PROFILE, "mode": args.command, "recipe": recipe,
                "runner_sha256": runner_sha256, "engine_result": result}
    with (output / MANIFEST).open("x", encoding="utf-8") as stream:
        json.dump(manifest, stream, indent=2)
        stream.write("\n")
    print(f"{args.command} passed; result: {output / MANIFEST}")
    return 0


def parser():
    result = argparse.ArgumentParser(
        prog="sme-semantic-serial",
        description="Test-backed offline capture/replay for the fixed original four-stem fixture; SERIAL by default.",
        epilog="Only the named recipes; paired host capture is explicit opt-in with canonical sequential replay. "
               "No arbitrary projects/media or transitions, RT/device playback, or public-complete tape.")
    commands = result.add_subparsers(dest="command", required=True)
    for name in ("capture", "replay"):
        command = commands.add_parser(name)
        command.add_argument("--runner", type=Path, default=DEFAULT_RUNNER,
                             help="trusted prebuilt qualification runner (default: repository zig-out/bin/sme-semantic-serial-runner)")
        command.add_argument("--output", required=True, type=Path,
                             help="new directory under an existing exclusively owned parent; never overwritten")
        if name == "capture":
            command.add_argument("--recipe", choices=tuple(RECIPES), default="ten-seconds",
                                 help="ten-seconds: 480000 frames/stem (default); short: 16384 frames/stem; "
                                      "original-cue-transition: 384000 source + 16384 target frames/stem; "
                                      "paired-stable-loop: 16384 frames/stem; paired-original-cue-transition: "
                                      "384000 source + 16384 target frames/stem, with bounded paired regions only")
        else:
            command.add_argument("--input", required=True, type=Path,
                                 help="successful capture directory from this launcher; recipe is read from its manifest")
    return result


def main():
    args = parser().parse_args()
    try:
        return run(args)
    except (InvalidRun, OSError, ValueError) as error:
        print(f"sme-semantic-serial: {error}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        print("sme-semantic-serial: interrupted; incomplete output is retained", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
