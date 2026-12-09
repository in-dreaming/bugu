#!/usr/bin/env python3
"""Bounded subprocess regressions for the native live pipe, retaining raw evidence."""
import argparse
import array
import hashlib
import json
import math
import os
from pathlib import Path
import selectors
import subprocess
import time


def case(executable, bundle, evidence, mode):
    p = subprocess.Popen([executable, '--bundle', bundle], stdin=subprocess.PIPE,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    sel = selectors.DefaultSelector()
    sel.register(p.stderr, selectors.EVENT_READ, 'err')
    if mode != 'backpressure':
        sel.register(p.stdout, selectors.EVENT_READ, 'pcm')
    if mode == 'startup-eof':
        p.stdin.close()
    elif mode == 'broken-output':
        sel.unregister(p.stdout)
        p.stdout.close()
    pcm = bytearray()
    errors = bytearray()
    events = []
    pending = bytearray()
    started = None
    acted = False
    deadline = time.monotonic() + 65
    while sel.get_map():
        if time.monotonic() > deadline:
            (evidence / f'{mode}.pcm').write_bytes(pcm)
            (evidence / f'{mode}.ndjson').write_bytes(errors)
            p.kill()
            p.wait()
            raise AssertionError(f'{mode}: child did not close within deadline')
        for key, _ in sel.select(0.05):
            data = os.read(key.fd, 65536)
            if not data:
                sel.unregister(key.fileobj)
                continue
            if key.data == 'pcm':
                pcm.extend(data)
            else:
                errors.extend(data)
                pending.extend(data)
                while b'\n' in pending:
                    line, _, tail = pending.partition(b'\n')
                    pending = bytearray(tail)
                    record = json.loads(line)
                    events.append(record)
                    if record['event'] == 'ready' and mode == 'ready-stop':
                        p.stdin.write(b'stop\n'); p.stdin.flush()
                        acted = True
                    if record['event'] == 'start' and record['terminal'] == 'executed':
                        started = time.monotonic()
        if started is not None and not acted and time.monotonic() - started > 0.65:
            if mode == 'stop':
                p.stdin.write(b'stop\n'); p.stdin.flush()
            elif mode == 'playing-eof':
                p.stdin.close()
            elif mode == 'invalid-command':
                p.stdin.write(b'state pursuit\n'); p.stdin.flush()
            acted = True
    code = p.wait(timeout=5)
    if mode == 'backpressure':
        pcm.extend(p.stdout.read())
    if not p.stdin.closed:
        p.stdin.close()
    (evidence / f'{mode}.pcm').write_bytes(pcm)
    (evidence / f'{mode}.ndjson').write_bytes(errors)
    assert not pending, (mode, 'partial diagnostic')
    closed = [e for e in events if e['event'] == 'closed']
    assert len(closed) == 1 and closed[0]['cleanup_complete'] and closed[0]['worker_joined'] and closed[0]['provider_live'] == 0, (mode, events)
    expected = 0 if mode in ('stop', 'playing-eof', 'startup-eof', 'ready-stop') else 2
    assert code == expected, (mode, code, events)
    assert len(pcm) % 2048 == 0, (mode, 'incomplete PCM block', len(pcm))
    samples = array.array('f', pcm)
    assert all(math.isfinite(x) for x in samples), mode
    if mode in ('stop', 'playing-eof'):
        start = next(e for e in events if e['event'] == 'start')
        stop = next(e for e in events if e['event'] == 'stop')
        assert start['terminal'] == stop['terminal'] == 'executed', events
        assert len(samples) // 2 >= stop['frame'] + 512, (mode, 'missing stop tail')
        assert any(abs(x) > 1e-6 for x in samples[start['frame'] * 2:stop['frame'] * 2]), (mode, 'silence is not audio')
        assert all(abs(x) < 1e-6 for x in samples[(stop['frame'] + 32) * 2:]), (mode, 'nonzero post-stop tail')
    return {'case': mode, 'exit': code, 'bytes': len(pcm), 'sha256': hashlib.sha256(pcm).hexdigest(), 'events': events}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--executable', required=True)
    parser.add_argument('--bundle', required=True)
    parser.add_argument('--evidence', required=True)
    args = parser.parse_args()
    evidence = Path(args.evidence)
    evidence.mkdir(parents=True, exist_ok=False)
    results = []
    for mode in ('stop', 'playing-eof', 'startup-eof', 'ready-stop', 'backpressure', 'broken-output', 'invalid-command'):
        result = case(args.executable, args.bundle, evidence, mode)
        results.append(result)
        print(json.dumps(result), flush=True)
        (evidence / 'results.json').write_text(json.dumps(results, indent=2) + '\n')


if __name__ == '__main__':
    main()
