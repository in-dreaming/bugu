# Musical-position exit Cue authoring

This adds musical coordinates and an explicit snap grid to the existing source
waveform exit-Cue workflow. It does not add tempo/meter editing or a new native
profile. The exact existing profile is 120 BPM, 4/4, 960 PPQ, 48 kHz, 25 source
frames per tick; entry remains zero and transition overlap remains unchanged.

Coordinates are LOCAL to the selected original source/segment, not the whole
song or a runtime transport position. Bars and beats start at one; tick within a
beat starts at zero (0–959):

    tick = (bar - 1) * 3840 + (beat - 1) * 960 + tickWithinBeat
    sourceFrame = tick * 25

The existing allowed exit range is 2880–4608 ticks, or 1:4:000 to 2:1:768.
A native-returned legal Cue need not lie on the selected grid. Opening a view,
changing a grid or loading a waveform never quantizes it or submits an edit.

Choose tick, quarter-note, eighth-note or sixteenth-note waveform snapping
(1/960/480/240 ticks). Projection is directly from the chosen integer source
frame to a tick-zero-aligned grid; nearest point wins and exact half-grid ties
go later. No double rounding through an intermediate tick is used. The 25-frame
tick has no integer midpoint: offset12 stays and offset13 advances. An invalid
or out-of-range projected result is rejected, never clamped to a legal endpoint.
For example, eighth-note snapping at tick4608 proposes4800 and is rejected.

Manual musical-coordinate input is exact to a tick and is NOT silently changed
by the waveform snap selection. Inspect the candidate music/tick/frame position
and displacement, then explicitly apply. The existing bound set-exit-cue native
transaction is authoritative; UI conversion does not grant new permissions.

The musical ruler is a visual source reference. Existing raw tick editing stays
available. Stale source/session/revision/policy, changed source selection,
operation ownership or reopening retires old proposals. Undo/redo/save/reopen
use existing versioned history. Native output, saved source and real runtime
receipts must verify the result; a drawn line is not runtime validation.

This feature is not arbitrary tempo maps, meter changes, entry-Cue/fill editing,
Stinger+Cue composition, real-time Live, physical listening, Windows support or
complete SME v1 acceptance. Those remain separately scoped work. No performance
sampling or optimization is part of this slice.
