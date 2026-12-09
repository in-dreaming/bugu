# Inspect and reproduce a runtime handoff

A recipient can now use a trusted compatible offline authoring kit directly on
an exported runtime ZIP. No manual extraction, five-file hash checking, native
binary lookup or WAV comparison is required. This is the bounded Linux x86_64
host-targeted development workflow, not an SDK, Live session or complete SME v1.
The exact kit Node version, glibc and CPU/host restrictions still apply.

## Sender

Save the desired project, Build its default or explicit custom route, then export
and download the runtime ZIP. After its bytes are verified, the editor displays a
read-only delivery summary with the **complete ZIP SHA-256** and example commands.
Send that digest with the ZIP through a trusted channel. It is not the inner bank,
WAV or manifest hash. No information is sent automatically. Current-draft audition
still cannot be exported. Project/source/history and original media stay untouched.

## Recipient

Use a kit obtained and verified through a trusted channel. Substitute your actual
absolute canonical paths and the sender's 64-character lowercase digest:

```sh
node /ABS/KIT/kit.mjs inspect-handoff /ABS/EXPORT.zip EXPECTED_SHA256
node /ABS/KIT/kit.mjs reproduce-handoff /ABS/EXPORT.zip EXPECTED_SHA256 /ABS/NEW-OUTPUT
```

`inspect-handoff` is read-only. It checks the kit, runtime pin, expected archive
digest, exact eight stored-ZIP members, CRC/header agreement, strict metadata,
profile, graph/route bindings and preview declarations. It neither extracts files
nor launches native code. It does **not** decode or semantically admit the bank,
verify historical source ancestry or independently establish licensing/authorship.

`reproduce-handoff` does those checks again, creates a new private output, retains
input.zip and exactly five bundle files, and invokes only the already verified
kit-owned runtimeV3 with fixed arguments. The ZIP cannot select a program or add
arguments. Its runtime pin must match the kit; the producer's author-tool hash is
retained provenance, not executable authority or a requirement to run that author
version. The native consumer admits the actual compiled bank, profile and exact
route program, including Cue semantics, before rendering. The recipient then
checks all seven native outputs, actual route/requests/cleanup observations and
exact preview WAV bytes/hash. It never auto-plays audio.

The output must not exist and must be outside the kit and disjoint from the input
ZIP. Symlink components are rejected. Existing output is never adopted, overwritten
or cleaned. Limits remain 24 MiB ZIP, 16 MiB bank, eight exact uncompressed members,
64 KiB metadata (16 KiB policy), 2–8 states, 1–8 edges, 0–8 route hops and 16 sources.
Stored ZIP only: compression, links, duplicate/colliding names, extra files, path
traversal, extras/comments/gaps and inconsistent local/central headers are refused.
There is no compressed-data expansion. Original runtime 180-second, log 8 MiB,
work 256 MiB and native output 8 MiB limits are unchanged.

## Results, cancellation and recovery

Only a completed `success.json` is a verified reproduction receipt. It binds the
input ZIP, verified kit manifest/runtime, fresh output tree/report, exact WAV and
route. `render/output.wav` is the result; the process never overwrites the sender's
ZIP. The producer's old report hash is not required to equal the fresh report:
operational observations are validated and a fresh hash is recorded.

`request.json` records the admitted job. Failure/cancellation leaves input,
partial output and bounded logs, and writes `failure.json` when possible. No retry
or cleanup is automatic. SIGINT/SIGTERM before final receipt commit cancels and
awaits the existing process-group cleanup. If custody is unknown, stop and inspect
that process before another run. Abrupt kill or a write failure can leave only an
incomplete request; never infer success from the presence of WAV/logs.

A fsynced `result.pending.json` is only a candidate. The final synchronous,
exclusive hard link to `success.json` is the commit point; the candidate is retained.
A signal handled before commit cancels; after commit, the finished result remains
successful. Neither file alone proves crash/power-loss durability. Filesystem
checks assume trusted cooperating local writers, not hostile-writer isolation.

An intact package and matching expected digest bind selected bytes; they are not
publisher signatures. A passing reproduction proves this bounded offline native
execution, observed cleanup and byte-identical WAV, not independent decoded-PCM
quality, musical quality, physical audio, browser behavior, portability across
machines, GUI/device qualification or the full SME v1 release.
