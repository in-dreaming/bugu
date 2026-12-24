#!/usr/bin/env python3
"""Build and run the independent native Win32 job lifecycle probe.

No production launcher is enabled by this gate. On non-Windows the caller may
cross-compile separately, but this runner deliberately refuses to pass there.
"""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import subprocess

SCENARIOS = (
    "graceful", "deadline", "last-handle-close", "worker-first-descendant",
    "owner-normal-exit", "owner-abrupt-exit", "unrelated-sibling-survived",
)


EXPECTED = SCENARIOS + SCENARIOS + ("handle-balance",)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--zig", default="zig")
    parser.add_argument("--work-dir", type=Path, required=True)
    parser.add_argument("--optimize", choices=("O0", "O2"), required=True)
    args = parser.parse_args()
    if platform.system() != "Windows" or platform.machine().lower() not in ("amd64", "x86_64"):
        parser.error("native Windows x64 required")
    root = Path(__file__).resolve().parents[1]
    work = args.work_dir.resolve()
    work.mkdir(parents=True, exist_ok=False)
    out = work / "job custody 验收.exe"
    source = root / "tests/sme/windows/job_custody_probe.c"
    # Keep exact native binary identity and raw stdout/stderr, even on failure.
    cmd = [args.zig, "cc", "-target", "x86_64-windows-gnu", "-std=c11", "-municode",
           "-Wall", "-Wextra", "-Werror", "-O0" if args.optimize == "O0" else "-O2",
           str(source), "-o", str(out)]
    build = subprocess.run(cmd, capture_output=True, timeout=240, check=False)
    (work / "build.stdout.log").write_bytes(build.stdout)
    (work / "build.stderr.log").write_bytes(build.stderr)
    print(build.stdout.decode(errors="replace"), end="", flush=True)
    print(build.stderr.decode(errors="replace"), end="", flush=True)
    if build.returncode:
        raise SystemExit(build.returncode)
    run = subprocess.run([str(out)], cwd=work, shell=False, capture_output=True, timeout=180, check=False)
    (work / "probe.stdout.log").write_bytes(run.stdout)
    (work / "probe.stderr.log").write_bytes(run.stderr)
    print(run.stdout.decode(errors="replace"), end="", flush=True)
    print(run.stderr.decode(errors="replace"), end="", flush=True)
    observed = [line.split()[1] for line in run.stdout.decode("ascii").splitlines() if line.startswith("PASS ")]
    result = dict(platform=platform.platform(), optimize=args.optimize, argv=cmd,
                  source_sha256=hashlib.sha256(source.read_bytes()).hexdigest(),
                  binary_sha256=hashlib.sha256(out.read_bytes()).hexdigest(),
                  stdout_sha256=hashlib.sha256(run.stdout).hexdigest(),
                  stderr_sha256=hashlib.sha256(run.stderr).hexdigest(),
                  exit_code=run.returncode, observed=observed, expected=list(EXPECTED))
    (work / "result.json").write_text(json.dumps(result, indent=2), encoding="utf-8")
    print(json.dumps(result), flush=True)
    if run.returncode or run.stderr or observed != list(EXPECTED):
        raise SystemExit(1)


if __name__ == "__main__":
    main()
