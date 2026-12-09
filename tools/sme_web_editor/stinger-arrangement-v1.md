# Explicit constant-tempo Stinger arrangement v1

This is an additive author capability, not an upgrade to the meaning of the narrow `bugu.sme.constant-tempo-stinger-edit/v1` capability. A new versioned author may emit both that existing capability and:

```json
{"constant_tempo_stinger_arrangement":{"schema":"bugu.sme.constant-tempo-stinger-arrangement/v1"}}
```

The independent marker is valid only for the versioned constant-tempo Stinger role, with its supported tempo facts and retained overlay, without Cue timing or fixed sidechain. It does not enable ordinary-author admission, ordinary media updates, checkpointing or Live. Individual layout, initial-state, sound-swap and membership capabilities are still required for their respective commands. Source metadata alone or a browser-supplied flag cannot grant this role.

## Editing and history

The new role admits existing bounded retarget, edge add/remove, state split/merge, node positioning, initial state, cross-state sound swap and track add/remove operations, in addition to gain, Stinger parameters and undo/redo. Existing source/plan/revision bindings, graph limits and semantic preservation checks still apply. Changes run through the explicit Stinger-aware compile path, not a fallback ordinary compiler. Ordinary arrangement must not change overlay definition or audio bytes. The UI must use preserved source layout rather than replace it with default positions.

First attachment remains a fresh-copy operation and still resets history in the new copy only; migration of pre-attachment history is not part of this capability. Once attached, arrangement and Stinger changes share the same versioned history. Saved copies, imports and restart candidates must retain their complete plans and capability provenance. An older native tool that cannot execute a newer history must reject it, never discard unsupported actions or silently downgrade the recovered draft.

## Compatibility and acceptance

Old narrow Stinger snapshots remain valid without this new marker, and retain their previous limited controls. An invalid marker, marker without the old versioned role, or unsupported combined profile is rejected. Ordinary, Cue and fixed-sidechain profiles do not gain additional permissions.

Qualification must cover actual native 128/150 BPM workflows, all existing arrangement operations, mixed undo/redo and save/reopen, source/media preservation, stale requests, exported/imported history and new-process recovery. Native and HTTP tests do not by themselves qualify physical audio devices, real browser interaction, Live, Windows, complete GPU dependencies or the whole SME v1 release. Current evidence and pass/fail counts belong in the associated validation report, not inferred from this contract.
