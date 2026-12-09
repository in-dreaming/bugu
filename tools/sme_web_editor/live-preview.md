# Initial-only browser live bridge

This opt-in route is **not** cross-state preview. It accepts only a saved original
V1 fixed four-state/four-track project after a successful current Build. V2/V3
are rejected. The browser plays PCM from the native callback, never output.wav.
The null device supplies the native callback clock, not an audible server output.
Audio goes through the **current browser's WebAudio destination**, which remains
subject to browser/OS output selection. No physical device qualification is made.

Register an ELF executable `initialLive: {path, sha256}` in launch `executables`.
It must implement `sme-initial-live --bundle <absolute owned bundle>`. The existing
launch hash, loopback Host, exact Origin and X-Bugu-Token protections remain. No
browser-supplied path or executable argument is accepted. The current Build's
bundle tree hash is checked before and after capture. The native tool separately
checks bundle and initial-only bank capability. Only one engine operation is
admitted, including during close. Opening a V1 project is insufficient to enable
Play: it must be saved and have a current completed Build.

POST `/api/sessions/<id>/live`, JSON `{requestId,instanceId,expectedRevision}`,
now admits an identified operation and returns 202 `{operationId,instanceId}`;
it does not start native audio. The original current Play interaction consumes
GET `/api/operations/<operationId>/live-stream` once. Exact admission retries
resolve identity but never replay audio. An unconsumed reservation expires;
Stop before consumption cancels it without a native process. See the complete
[receipt-bound lifecycle contract](../../docs/sme/live-receipt-lifecycle-v1.md).

One native route performs one Play. Repeated stream consumption rejects; a new
explicit Play is available only after the prior terminal receipt, native custody
and local teardown have been confirmed. Client Stop/close/navigation closes the
stream and requests operation cancellation; the native tool performs emergency
Stop and Close. Browser Stop immediately stops scheduled WebAudio sources, but
does not by itself release the retained operation identity or UI ownership. The
native 32-frame ramp is not claimed to be heard on a client-aborted stream.

HTTP body `application/x-bugu-live-v1` consists of `[kind:u8,length:u32le,payload]`.
Kind 1 holds up to 8192 bytes of interleaved stereo f32le PCM at 48000 Hz; pipe and
HTTP chunk boundaries are arbitrary. Kind 2 holds up to 4096 bytes of native
NDJSON event JSON. Ready/PCM arrival is not proof of Start: only an executed Start
receipt changes the UI to started. `closed` must confirm cleanup, joined Worker,
and zero live providers. An EOF without that receipt is an error. Even a valid
native closed receipt and EOF do not prove the server's final operation receipt
has been persisted or its admission gate released; the browser checks those
separate facts through the exact retained operation identity.

The native callback writes a preallocated SPSC queue. It never performs network,
pipe, file, allocation, or blocking operations. The native CLI owns bounded pipe
output and shuts down on overflow. Node continuously drains pipes, retains at
most 64 KiB of native event logs, and disconnects at 64 KiB pending HTTP output
rather than pausing the native pipe. Native cleanup has a 32-second grace period;
then the process group receives TERM, KILL, and an uncertain-custody timeout.
Reaping alone is not proof of orderly native cleanup. Missing receipts, failed
persistence or surviving process ownership poison admission and prevent a clean
shutdown marker. Logs, input identities and final receipts remain in the work
root. Running operations remain unresolved across restart until independently
confirmed, rather than replaying a Play.

Browser scheduling is bounded to approximately 120 ms plus one 256-frame block,
at most 32 sources, 64 KiB per HTTP read and 8192 bytes per protocol payload. Only
finite bounded samples are admitted. A suspended AudioContext stops and aborts;
late callbacks from an earlier Play cannot restart output. Main-thread stalls
can terminate preview; this is a fail-closed first slice, not an AudioWorklet or
long-duration low-latency product qualification. Each run is capped at 120 seconds.

Validation must distinguish native callback/oracle evidence, actual HTTP PCM and
receipt evidence, browser WebAudio consumption, and physical audibility. DOM/unit
tests alone prove neither native audio nor physical hardware. See retained run
reports for the exact checks actually executed; this document is a contract, not
a blanket passed claim.

Queue retention uses confirmed scheduled end times on the AudioContext clock,
not delivery of main-thread ended events. Ended-event delays do not enlarge the
32-source admission limit. A node is admitted before allocation and retains an
unknown end until start submission is checked with one default 128-frame render
quantum still ahead. Ambiguous/late submission stops output rather than guessing
an end or skipping PCM. Normal EOF requires native cleanup and then drains only
the already bounded scheduled tail, with a 1500 ms monotonic timeout and immediate Stop
cancellation. A browser disconnect receipt confirms native cleanup, not end-to-end
playback; native bytes may include data drained after the browser disconnected.

Browser minimum start lead is two default128-frame WebAudio quanta plus1ms
at48kHz (6.333ms), while the post-submission requirement remains one full
quantum. The last confirmed end remains the reference for both50mslateness
checks, including allocation/decode.32nodes,120msplusoneblock,64KiB/read,
Infinity admission and bounded EOF drain remain unchanged. This is a narrow
browser scheduling guard fix, not qualification of intermittent native Worker
delays or an extension to V2/V3, Cue or state-transition live playback.
