# Fixed 6/8 author profile v1 — proposed native wire contract

120 quarter-note BPM, 6/8 with explicit [3,3] eighth-note grouping. 48k mono PCM16, PPQ960; 2880 ticks/72000 frames per bar, 11520 ticks/288000 frames per four-bar loop. Existing 6000-frame direct crossfade (240 ticks). No source conversion or retiming of existing projects.

## Policy (exact fields)
{"schema":"bugu.sme.scene-author/v3","profile":"bounded-directed-fixed-meter/v1","generator":"bugu.sme.graph-fixed-meter-preview/v1","default_route":"lowest-edge-id/v1","bpm":120,"bpm_unit":"quarter","meter_numerator":6,"meter_denominator":8,"beat_groups":[3,3]}

Bundle profile: `bounded_directed_fixed_meter_v1`.
No changes to meaning/admission of old policy/profile/generator names.

## Native snapshot
New optional `fixed_meter` exact object:
{"schema":"bugu.sme.fixed-meter/v1","bpm":120,"bpm_unit":"quarter","sample_rate":48000,"ppq":960,"meter_numerator":6,"meter_denominator":8,"beat_groups":[3,3],"bar_ticks":2880,"loop_ticks":11520,"bar_frames":72000,"loop_frames":288000,"fade_ticks":240,"fade_frames":6000}
New `fixed_meter_edit:{"schema":"bugu.sme.fixed-meter-edit/v1"}`.
Do NOT output constant_tempo*, cue_timing, Stinger or sidechain capability. Existing author_layout/initial_state_edit/layer_sound_swap/layer_membership_edit only after role-aware validation. Standard graph/gain/layout/initial/swap/membership/undo/redo/save supported; meter/BPM mutation not supported.

## Recipe
`schema: "bugu.sme.scene-recipe/fixed-meter-v1"` plus the same required recipe generation/project_name/timing/preview_preset/scenes fields as v2, and required exact:
`profile:"bounded-directed-fixed-meter/v1", bpm:120, bpm_unit:"quarter", meter_numerator:6, meter_denominator:8, beat_groups:[3,3]`.
Timing:48000Hz,1 channel,loop_start0,loop_end288000,entry_frame0,exit_frame72000,fade_frames6000,render_quantum256. Exact canonical PCM16 required. Staging policy file `fixed-meter-author.json`.
Creation result schema `bugu.sme.create-scene-result/fixed-meter-v1`, preflight schema `bugu.sme.stem-preflight/fixed-meter-v1`; each returns `fixed_meter` object above and existing hashes/source facts. No constant_tempo field.

## Real source / bank
Tempo span start/end120000, numerator6 denominator8, groups range(first0,count2), two authored beat_groups values3,3. Tempo loop_end_tick11520; exit cue tick2880; segment/import loops288000. Compiler must materialize actual meter/group/beat/bar tables, verified from bank by independent oracle.

## Scope and negative contract
Fresh explicit creation only; no implicit conversion/reset of history. No meter/tempo editing, no entry/fill, no exit-Cue editing, no Stinger/sidechain, no media-update/checkpoint pins, no Live. Ordinary readonly source/catalog can follow separately once strict Web validation supports the actual profile. Reject additional/altered meter fields on legacy schemas and unsupported grouping/BPM/meter combinations.

## Review status
Approved implementation contract by parent. Native internal helpers may parameterize fixed timing; old wire shapes/strict gates must remain unchanged.

Initial release excludes portable import/export and external runtime export; internal Build evidence still verifies bundle rigorously. Readonly source features remain unavailable unless separately strictly qualified. Runtime uses a new explicit fixed-meter admission entry; legacy scene-edge/live gates remain unchanged. Compiled bank meters/groups/beats/bars must independently prove 72000-frame bars,36000-frame grouped pulses,[3,3],288000-frame loop.
