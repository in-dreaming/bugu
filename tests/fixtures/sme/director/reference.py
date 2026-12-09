#!/usr/bin/env python3
"""Independent exact-integer SME selector-v1 reference; no Zig/runtime imports.

Default/--check verifies the immutable selector-v1.json. --emit prints a proposed
replacement for deliberate review; it never updates the checked-in golden.
Algorithm and semantic assumptions are recorded in reference-review.md.
"""
import argparse
from collections import Counter
from dataclasses import dataclass, field
import json
from pathlib import Path

MODULUS = 2**64
MASK = MODULUS - 1
GAMMA = 0x9E3779B97F4A7C15
DOMAIN = 0x534D4553454C3031


def mix64(word):
    """SplitMix64 output permutation, arithmetic explicitly modulo 2**64."""
    word = ((word ^ (word >> 30)) * 0xBF58476D1CE4E5B9) % MODULUS
    word = ((word ^ (word >> 27)) * 0x94D049BB133111EB) % MODULUS
    return word ^ (word >> 31)


class Stream:
    def __init__(self, state):
        self.state = state
        self.draws = 0

    def next(self):
        self.state = (self.state + GAMMA) % MODULUS
        self.draws += 1
        return mix64(self.state)

    def bounded(self, bound):
        if not 1 <= bound < MODULUS:
            raise ValueError("InvalidMusicGraph")
        # Largest equal-size set of residue classes in the u64 domain. Dropping
        # [0, 2**64 mod bound) is equivalent to production unsigned negation.
        cutoff = MODULUS % bound
        for _ in range(16):
            value = self.next()
            if value >= cutoff:
                return value % bound
        raise ValueError("ResourceLimitExceeded")


def attempt_stream(seed, selector_id, epoch):
    # Derive the stream mathematically, without copying stateful runtime calls.
    first = mix64(((seed ^ DOMAIN ^ selector_id) + GAMMA) % MODULUS)
    return Stream(((first ^ epoch) + GAMMA) % MODULUS)


@dataclass
class ReferenceState:
    epoch: int = 0
    revision: int = 0
    cursor: int = 0
    history: list = field(default_factory=list)


def select(case, state, enabled):
    state.epoch += 1
    mode = case["kind"]
    segments = case["segments"]
    weights = case["weights"]
    window = case["window"]
    raw = [i for i in range(len(segments)) if enabled[i]
           and (mode not in ("weighted_random", "no_repeat") or weights[i])]
    recent = set(state.history[-window:]) if window else set()
    exclusions = {
        "sequence": set(range(state.cursor)),
        "shuffle": {i for i, sid in enumerate(segments) if sid in state.history},
        "no_repeat": {i for i, sid in enumerate(segments) if sid in recent},
        "history": {i for i, sid in enumerate(segments) if sid in recent},
    }.get(mode, set())
    eligible = [i for i in raw if i not in exclusions]
    reset = not eligible and case["exhaustion"] == "reset"
    if reset:
        eligible = raw
    if not eligible:
        if case["exhaustion"] == "fallback":
            return {"segment": case["fallback"], "candidate": None,
                    "epoch": state.epoch, "reset": False, "fallback": True,
                    "history_revision": state.revision, "error": None}
        return {"segment": None, "candidate": None, "epoch": state.epoch,
                "history_revision": state.revision, "reset": False,
                "fallback": False, "error": "TransitionNotFound"}
    if mode == "shuffle":
        picked = eligible[attempt_stream(case["seed"], case["selector_id"], state.epoch).bounded(len(eligible))]
    elif mode in ("weighted_random", "no_repeat"):
        draw = attempt_stream(case["seed"], case["selector_id"], state.epoch).bounded(sum(weights[i] for i in eligible))
        # Cumulative intervals, rather than the runtime subtractive scan.
        ends = [sum(weights[j] for j in eligible[:n + 1]) for n in range(len(eligible))]
        picked = eligible[next(n for n, end in enumerate(ends) if draw < end)]
    elif mode == "history":
        history = [] if reset else state.history
        frequencies = Counter(history)
        last = {sid: i + 1 for i, sid in enumerate(history)}
        picked = min(eligible, key=lambda i: (frequencies[segments[i]], last.get(segments[i], 0), i))
    else:
        picked = eligible[0]
    return {"segment": segments[picked], "candidate": picked,
            "epoch": state.epoch, "history_revision": state.revision,
            "reset": reset, "fallback": False, "error": None}


def commit(case, state, choice):
    if case["kind"] == "sequence" and not choice["fallback"]:
        state.cursor = choice["candidate"] + 1
    # A reset may clear exactly the history it was chosen against. A receipt
    # arriving after another real entry must preserve that intervening history.
    if choice["reset"] and state.revision == choice["history_revision"]:
        state.history = []
    if case["kind"] == "shuffle":
        # This state is set-like consumed membership, not general recency. A
        # real entry outside the authored pool cannot consume or reopen a bag
        # member. Conversely an in-pool fallback consumes its member even when
        # eligibility conditions had excluded it from ordinary selection.
        entered = choice["segment"]
        if entered in set(case["segments"]) and entered not in state.history:
            state.history.append(entered)
        assert len(state.history) <= len(case["segments"]) <= case["capacity"]
    elif case["capacity"]:
        state.history = (state.history + [choice["segment"]])[-case["capacity"]:]
    state.revision += 1


def run_case(case):
    state = ReferenceState()
    results = []
    for enabled, do_commit in zip(case["enabled"], case["commit"], strict=True):
        choice = select(case, state, enabled)
        if do_commit and choice["error"] is None:
            commit(case, state, choice)
        results.append(choice | {"history": state.history.copy(),
                                "cursor": state.cursor, "revision": state.revision})
    return case | {"expected": results}


def make_case(name, kind, *, seed=0x0123456789ABCDEF, selector_id=0xFEDCBA9876543210,
              count=24, exhaustion="reset", capacity=4, window=0,
              enabled=None, commits=None, segments=None, weights=None, fallback=113):
    segments = segments or [101, 103, 107, 109]
    return run_case({"name": name, "kind": kind, "seed": seed,
                     "selector_id": selector_id, "segments": segments,
                     "weights": weights or [0, 1, 3, 6], "capacity": capacity,
                     "window": window, "exhaustion": exhaustion, "fallback": fallback,
                     "enabled": enabled or [[True] * len(segments) for _ in range(count)],
                     "commit": commits or [True] * count})


def document():
    # Canonical SplitMix64 seed-zero reference outputs provide an anchor outside
    # our SME stream derivation. This fails before fixture generation on drift.
    rng = Stream(0)
    assert [rng.next() for _ in range(3)] == [
        0xE220A8397B1DCDAF, 0x6E789E6AA1B965F4, 0x06C45D188009454F]
    cases = []
    for kind in ("fixed", "sequence", "weighted_random", "shuffle", "no_repeat", "history", "condition"):
        kwargs = {"window": 2} if kind in ("no_repeat", "history") else {}
        if kind == "fixed":
            kwargs |= {"segments": [101], "weights": [1], "capacity": 0}
        if kind == "history":
            kwargs |= {"capacity": 6}
        if kind == "condition":
            kwargs |= {"enabled": [[i != n % 4 for i in range(4)] for n in range(24)]}
        cases.append(make_case(kind, kind, **kwargs))
    for seed in (0, MASK):
        cases.append(make_case(f"weighted-seed-{seed}", "weighted_random", seed=seed))
    cases.append(make_case("weighted-stable-id-change", "weighted_random", selector_id=0xFEDCBA9876543211))
    cases.append(make_case("shuffle-uncommitted-attempts", "shuffle", commits=[i % 3 != 0 for i in range(24)]))
    cases.append(make_case("sequence-uncommitted-attempts", "sequence", commits=[i % 3 != 0 for i in range(24)]))
    masks = [[True, True, False, False], [False, False, False, False], [False, False, True, True]] * 8
    for policy in ("reset", "reject", "fallback"):
        cases.append(make_case(f"weighted-eligibility-{policy}", "weighted_random", enabled=masks, exhaustion=policy))
    for policy in ("reset", "reject", "fallback"):
        cases.append(make_case(f"no-repeat-full-window-{policy}", "no_repeat", window=4, weights=[1, 1, 1, 1], exhaustion=policy))
    cases.append(make_case("history-window-and-frequency", "history", capacity=6, window=1,
                           enabled=[[i != (n // 4) % 4 for i in range(4)] for n in range(24)]))
    cases.append(make_case("max-u32-weights", "weighted_random", weights=[0xFFFFFFFF] * 4))
    cases.append(make_case("shuffle-partial-eligible-bag", "shuffle",
                           enabled=[[True, True, False, False]] * 24))
    # Explicit semantic regressions. Expected values come only from this model,
    # with invariants below that do not depend on RNG candidate ordering.
    external = make_case("shuffle-external-fallback-retains-consumed-bag", "shuffle", exhaustion="fallback")
    full_bag = external["expected"][3]["history"]
    assert set(full_bag) == set(external["segments"])
    assert all(row["fallback"] and row["segment"] == 113 and row["history"] == full_bag
               for row in external["expected"][4:])
    cases.append(external)
    internal = make_case("shuffle-in-pool-fallback-consumes-condition-false-member", "shuffle",
                         exhaustion="fallback", fallback=101,
                         enabled=[[False] * 4] + [[True] * 4 for _ in range(23)])
    assert internal["expected"][0]["fallback"] and internal["expected"][0]["history"] == [101]
    assert {row["segment"] for row in internal["expected"][:4]} == set(internal["segments"])
    assert all(row["fallback"] and row["segment"] == 101 for row in internal["expected"][4:])
    cases.append(internal)
    initially_external = make_case("shuffle-external-fallback-before-any-pool-entry", "shuffle",
                                   exhaustion="fallback",
                                   enabled=[[False] * 4 for _ in range(3)] + [[True] * 4 for _ in range(21)])
    assert all(row["history"] == [] and row["revision"] == index + 1
               for index, row in enumerate(initially_external["expected"][:3]))
    assert set(initially_external["expected"][6]["history"]) == set(initially_external["segments"])
    cases.append(initially_external)
    bounded = []
    for state in (0, MASK, 0x1020304050607080):
        for bound in (1, 3, 7, 0x8000000000000001, MASK):
            rng = Stream(state)
            result = rng.bounded(bound)
            bounded.append({"state": state, "bound": bound, "result": result, "draws": rng.draws})
    raw = []
    for seed, sid, epoch in ((0, 1, 1), (MASK, MASK, MASK), (0x0123456789ABCDEF, 0xFEDCBA9876543210, 1), (0x0123456789ABCDEF, 0xFEDCBA9876543210, 2)):
        rng = attempt_stream(seed, sid, epoch)
        raw.append({"seed": seed, "selector_id": sid, "epoch": epoch,
                    "outputs": [rng.next() for _ in range(8)]})
    failed = Stream(19462)
    try:
        failed.bounded(0x8000000000000001)
        raise AssertionError("bounded rejection budget must exhaust")
    except ValueError as exc:
        assert str(exc) == "ResourceLimitExceeded" and failed.draws == 16
    return {"fixture_version": 1, "algorithm_version": 1,
            "reset_contract": "clear history at receipt only if selection history_revision is still current",
            "shuffle_history_contract": "consumed authored-pool membership only; every actual fallback entry still increments revision",
            "integer_domain": "unsigned modulo 2^64; JSON integers require lossless u64 parsing",
            "oracle": "Python stdlib exact integers; independent from Zig production runtime",
            "bounded_vectors": bounded, "stream_vectors": raw,
            "bounded_exhaustion": {"state": 19462, "bound": 0x8000000000000001, "draws": 16},
            "cases": cases}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--emit", action="store_true", help="print a proposed golden; never overwrite it")
    parser.add_argument("--check", action="store_true", help="verify immutable checked-in golden (default)")
    args = parser.parse_args()
    expected = document()
    if args.emit:
        print(json.dumps(expected, indent=2) + "\n", end="")
        return
    path = Path(__file__).with_name("selector-v1.json")
    actual = json.loads(path.read_text())
    if actual != expected:
        raise SystemExit("FAIL: selector-v1.json differs from exact reference; review, do not auto-update")
    count = sum(len(c["expected"]) for c in actual["cases"])
    print(f"PASS: {len(actual['cases'])} cases, {count} selector attempts, "
          f"{len(actual['bounded_vectors'])} bounded and {len(actual['stream_vectors'])} stream vectors")


if __name__ == "__main__":
    main()
