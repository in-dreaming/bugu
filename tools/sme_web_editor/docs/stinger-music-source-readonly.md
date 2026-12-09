# Versioned Stinger projects: read-only music sources

The explicit constant-tempo Stinger author role can inspect and audition its
sixteen ordinary retained music sources. Bootstrap advertises separate
`constantTempoStingerMediaCatalogV1` and
`constantTempoStingerSourceAuditionV1` flags. Neither flag grants editing.

The native draft must retain its exact
`bugu.sme.constant-tempo-stinger-edit/v1` marker, valid supported immutable tempo,
and overlay, without Cue or fixed sidechain. The newer arrangement marker is
not required for reads: old narrow versioned projects remain readable.
Unversioned overlay projects are not upgraded by their contents or filename.
The configured pinned native author still owns preview/source admission.

The catalog remains sixteen MUSIC sounds, with assignments and independent
source declarations. The Stinger WAV is a separate retained overlay asset and
is never inserted as a seventeenth interchangeable music sound. Source rights
are user declarations, not independently verified licences.

Workflow: explicitly check the catalog; filter all/assigned/unassigned/declared
sources; select and load a verified original music file; then explicitly press
Play. The sound has no layer gain, mix, Stinger trigger or Live processing.
Source loading checks exact canonical PCM16 mono 48 kHz loop length, bytes and
SHA256 before authorizing playback. It does not convert or normalize input.

Use the existing independently authorized arrangement controls. Editing,
undo/redo, changed revision/authority/session, navigation or lost capabilities
invalidates retained source playback. Save/reopen requires a fresh check and
explicit load/play. Selecting another project stops retained source playback.
Nothing automatically starts audio.

HTTP reads keep revision/draft/plan/authority/file and surrounding project-tree
checks, cancellation and read custody. A catalog or audition does not add an
operation/history entry, publish a new project, consume action budget or run a
native tool. Source response custody lasts until flush or disconnect.

This adds neither music-file replacement, checkpoint, arbitrary tempo editing,
Cue/sidechain combinations, portability migration nor V2/V3 Live. Existing
ordinary/Cue catalogs keep their original bootstrap flags. Native binaries,
project/ZIP schemas, recovery contracts and tool pin rules are unchanged.

Tests separate unit/DOM simulation from real pinned-native HTTP workflow.
Neither category proves real-browser audio decoding/output, physical listening,
Windows/device operation or complete SME v1 qualification.
