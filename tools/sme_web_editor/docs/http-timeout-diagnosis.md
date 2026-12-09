# HTTP timing diagnostics

The optional `diagnostics/http_timing.mjs` preload observes bounded test runs. It
is not imported by the server or normal test command. It does not change
production timeouts, executable pins, admission, cancellation, or receipt rules.

Use a fresh, private evidence directory and preserve the actual Node exit:

```sh
mkdir /tmp/bugu-http-trace-unique
BUGU_HTTP_TRACE_DIR=/tmp/bugu-http-trace-unique \
node --import=./tools/sme_web_editor/diagnostics/http_timing.mjs \
  --test --test-concurrency=2 \
  tools/sme_web_editor/tests/draft-audition-http.unit.test.mjs \
  tools/sme_web_editor/tests/wav-preparation-http.unit.test.mjs \
  > /tmp/bugu-http-trace-unique/test.log 2>&1
status=$?
printf '%s\n' "$status" > /tmp/bugu-http-trace-unique/test.exit
```

Do not run other expensive jobs concurrently. Narrow with `--test-name-pattern`
when investigating a known failure. Do not increase timeouts or keep retrying
until green. Stop and preserve evidence when a failure appears.

Each process records metadata-only JSONL: monotonic/wall timing, filesystem
operations slower than 100 ms, child spawn/output/exit/close, HTTP request/finish
and socket lifecycle, fetch failures, CPU usage, RSS, and event-loop tick delay.
IO summaries include all calls. `BUGU_HTTP_TRACE_ALL_IO=1` is only for very small
probe self-tests. No bodies, headers, query strings, file contents, or command
arguments are recorded. Paths and route paths remain local diagnostic metadata.
Each line is capped at 4096 bytes and each process at 8 MiB; the final exit event
reports dropped records. An incomplete/capped trace cannot prove absence of an
event. Timing probes themselves add overhead. Child stdout observation must not
add a data listener or resume an otherwise paused pipe.

## 0cd2cce investigation boundary

The historical full suite was 1211/1218, with six draft-audition HTTP observer
failures and one WAV preparation observer failure. The old receipts show:

- Some operations completed successfully after the test observer gave up.
- The `generation` case produced mock output early but finalized much later.
- The `plan-tamper` case spent nearly its entire observer budget before child
  startup; test cleanup then cancelled it.
- These failures do not alone establish a production safety or child-lifecycle
  defect. The test's `after` hook can be the source of cancellation.

A separate historical native `ECONNRESET` lacked socket-level evidence.
Successful `Connection: close` runs do not establish its root cause. Keep this
transport symptom separate from operation/finalization latency.

The seven previously failed cases passed once with original timeouts and
concurrency 2 under a bounded metadata probe: 7/7, exit 0, 27.07 seconds, all 42
children closed, no fetch errors and no individual IO call over 100 ms. This is
a focused pass, not a full-suite pass or a causal diagnosis. The old failures
were not reproduced, so their root cause remains unresolved. No production fix
is justified by this experiment.

An earlier discarded probe mistakenly logged binary argument contents and grew
two oversized files. That interrupted run is invalid for qualification. Its
raw evidence is retained separately; its logs must not be loaded wholesale or
included in compact recovery archives. The replacement probe has payload-
exclusion, byte-bound, and passive-stream self-tests. Its stdout observation was
further made passive after the seven-case experiment; the final self-tests cover
that change. The seven-case result is not claimed as a run of that later edit.

Future reproduction must record the failure before teardown, then distinguish:
child start/output/close delay; filesystem/receipt delay; event-loop/CPU pause;
and a socket close racing a request. A real recurrence, or a controlled
single-variable experiment that recreates its mechanism, is required before a
root-cause claim or production change.

### Reading the next trace

- A normal monotonic tick with a long pending FS promise localizes the delay away
  from a blocked JavaScript loop; it does **not** distinguish filesystem service
  time from libuv worker-queue wait or host scheduling. Compare same-file FS
  latency and pending-call counts, then a single-variable thread-pool sizing
  experiment only if that pattern recurs. Do not label promise time as disk time.
- A long tick with high process CPU supports JavaScript/GC activity; a long tick
  with little process CPU supports descheduling/suspension. Neither alone names
  the host cause. RSS and context-switch deltas provide context, not proof.
- `spawn`, `child-output`, `child-exit`, and `child-close` separate startup, useful
  output, process exit, and pipe closure. An exit is not a durable operation
  receipt. Match these to the retained operation timestamps and phase.
- Match request local/remote ports with socket timeout/error/close events. A
  client reset without a matching server request is different from a server
  abort after headers. A keep-alive/close comparison must keep request order,
  response-body consumption, pacing and deadlines identical, without retries.

The smallest next run is the original seven-name filter below. It has not been
shown to reproduce the historical failure. If it stays green, use one bounded
original full-suite run with this validated probe to capture the missing
co-scheduling context; do not call another green subset a diagnosis.

```sh
--test-name-pattern='default native draft replay rejects (generation|plan-tamper|capture-tamper) before build|dirty operation-local route preserves zero-hop or repeated authored occurrences|old exact request retries resolve after newer edits|constant-tempo profiles keep exact downloads'
```
