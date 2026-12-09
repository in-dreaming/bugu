#!/usr/bin/env python3
"""Copy sixteen original MIT Lantern WAVs for one persistent four-state DIRECT cycle bank.
No generator, compiler, codec or runtime is invoked. The unused zero-step fill
is a source schema requirement, never referenced by the crossfade path.
"""
import argparse
import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import struct
import sys
import tomllib
import wave

HERE = Path(__file__).resolve().parent
REPOSITORY = HERE.parents[2]
RELATIVE = 'examples/sme/owned-scene-cycle-v1'
BASE_RELATIVE = 'examples/sme/owned-stage-v1'
SOURCE_BUDGET = 128 * 1024
STAGED_BUDGET = 16 * 1024 * 1024
AUDIO_BYTES = 12288704
DECODED_BYTES = 24576000
SELECTED = tuple(scene+'-'+stem for scene in ('explore','tension','combat','dialogue') for stem in ('harmony','bass','motif','percussion'))
REQUIRED_DIRECTORIES = ('audio', 'markers')
SOURCE_NAMES = ('project.toml', 'materialize.py', 'test_source.py', 'SOURCE-CONTRACT.json', 'scene-script-v1.json', 'schema-v1.json')
BASE_SHA = 'adcb7c115f49bb44f9c11da8a7d342e3c51352dc6c967aee0a5be8023e7a425e'
BASE_PATH = HERE.parent / 'owned-stage-v1/materialize.py'
if hashlib.sha256(BASE_PATH.read_bytes()).hexdigest() != BASE_SHA:
    raise ImportError('audited materializer changed')
spec = importlib.util.spec_from_file_location('lantern_scene_base', BASE_PATH)
base = importlib.util.module_from_spec(spec)
bytecode = sys.dont_write_bytecode
try:
    sys.dont_write_bytecode = True
    spec.loader.exec_module(base)
finally:
    sys.dont_write_bytecode = bytecode
direct = base.direct
require, digest, encoded_json = base.require, base.digest, base.encoded_json
# Exact fixture-only expected authored graph, not a replacement domain compiler.
# Constructed from the valid owned-stage resident source plus the mature
# runtime-context graph schema. Real compiler/loader evidence remains pending.
EXPECTED_PROJECT = {'schema': 'bugu.music.source/v1',
 'generation': 207,
 'initial_state': 'explore',
 'profile': 'lantern-owned-stage-v1',
 'required_capabilities': ['core', 'tempo', 'selection', 'transitions', 'bus', 'streaming'],
 'platforms': [{'id': 'lantern-owned-stage-v1',
                'profile_hash': '561c61a84b6db69479bf679cad9cdba7e3b11d29f05095219c5be233ec02b321',
                'resident_limit_bytes': 16777216,
                'max_bank_bytes': 16777216,
                'max_blob_bytes': 8388608,
                'max_chunk_bytes': 262144,
                'max_table_records': 4096,
                'max_grid_entries': 1048576,
                'max_tempo_spans': 65536,
                'max_logic_instructions': 4096,
                'max_logic_stack': 64,
                'max_planner_phases': 64,
                'max_planner_candidates': 4096,
                'max_fill_steps': 16,
                'max_required_chunks': 256,
                'planner_minimum_window_frames': 512}],
 'themes': [{'id': 'lantern', 'initial_segment': 'explore-loop'}],
 'buses': [{'id': 'music', 'layout': 'mono', 'channel_mask': 4}],
 'tempos': [{'id': 'four-bars-120',
             'ppq': 960,
             'spans': {'first': 0, 'count': 1},
             'loop_present': True,
             'loop_start_tick': 0,
             'loop_end_tick': 15360}],
 'tempo_spans': [{'id': 'steady-120',
                  'end_tick': 15360,
                  'start_milli_bpm': 120000,
                  'end_milli_bpm': 120000,
                  'numerator': 4,
                  'denominator': 4}],
 'sounds': [{'id': 'explore-harmony',
             'source': 'audio/explore-harmony.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'ede2f4f9a85951f7d8515d3a034b18204425479756712b253c177995d3252272',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'explore-bass',
             'source': 'audio/explore-bass.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '3c88f75469ef251dba8d3c28440f208fc3724c66a2dfe32e00974c04c08c32af',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'explore-motif',
             'source': 'audio/explore-motif.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'd3214c12e595629a583a1e42d48997a7c4b6fbc61dc40f71a83125b95d4b0545',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'explore-percussion',
             'source': 'audio/explore-percussion.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'a1b477aff2fbf80769df5f4ee5c678e4a1de52724bcce77767715b0c39af91ec',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'tension-harmony',
             'source': 'audio/tension-harmony.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'cba19e54f4fa8dac970c4491b16b7a3217f8fce333081ff09acba1f53db989e0',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'tension-bass',
             'source': 'audio/tension-bass.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '67308dc315b44c56abf558eb20ed452e319ae19a6ddc3de19035e8cd6f3ec65f',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'tension-motif',
             'source': 'audio/tension-motif.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '17aeed15e6cfeb2c9dc9f6310a7db5f34ff5050764b1fc285d660ddc95ca81d1',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'tension-percussion',
             'source': 'audio/tension-percussion.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '90bcf85cdbd5ce37764d94d162b0addc1c8085f54456aef41376314cd18d7737',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'combat-harmony',
             'source': 'audio/combat-harmony.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '638c779b91c4af4f3f937a1a0ef26f0ec64fb2ec9e1a97ab4c6ebf57bd01a7b8',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'combat-bass',
             'source': 'audio/combat-bass.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '7164a98b3c707ce0861284ab1b911dcec653a6732932be1948076260acbc857b',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'combat-motif',
             'source': 'audio/combat-motif.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '70abf722d68b75321be9fea5a83ad2263591b402904148b0cf0ea3c14f8f2b16',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'combat-percussion',
             'source': 'audio/combat-percussion.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '0a10675d160adf04fcc94d3ac8b8be90c5c391a53ea0c99599147d46c45f81e2',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'dialogue-harmony',
             'source': 'audio/dialogue-harmony.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'a2547eec72cec9cec77b4126548d5f61c4f4fbe179438621f40158642a259d4e',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'dialogue-bass',
             'source': 'audio/dialogue-bass.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '4426c434f52e298bbf812749b572c50d4d00843737783f24cb51bdd8051c88e2',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'dialogue-motif',
             'source': 'audio/dialogue-motif.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': '1d9a0e0ea3ae641d8b14106df2fe7bb630f0ff462e1bb3076039dd86f96bb102',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}},
            {'id': 'dialogue-percussion',
             'source': 'audio/dialogue-percussion.wav',
             'layout': 'mono',
             'channels': 1,
             'channel_mask': 4,
             'source_import': {'version': 1,
                               'source_hash': 'c2fbe465fcca634334e9cc4b3af76d2269e354b42b1690899ae2c6337724142a',
                               'source_rate_hz': 48000,
                               'source_layout': 'mono',
                               'source_channel_mask': 4,
                               'loop': {'start': 0, 'end': 384000}}}],
 'states': [{'id': 'explore', 'selector': 'explore-fixed', 'required': True},
            {'id': 'tension', 'selector': 'tension-fixed', 'required': True},
            {'id': 'combat', 'selector': 'combat-fixed', 'required': True},
            {'id': 'dialogue', 'selector': 'dialogue-fixed', 'required': True}],
 'selectors': [{'id': 'explore-fixed', 'kind': 'fixed', 'candidates': {'first': 0, 'count': 1}},
               {'id': 'tension-fixed', 'kind': 'fixed', 'candidates': {'first': 1, 'count': 1}},
               {'id': 'combat-fixed', 'kind': 'fixed', 'candidates': {'first': 2, 'count': 1}},
               {'id': 'dialogue-fixed', 'kind': 'fixed', 'candidates': {'first': 3, 'count': 1}}],
 'candidates': [{'id': 'explore-choice', 'segment': 'explore-loop'},
                {'id': 'tension-choice', 'segment': 'tension-loop'},
                {'id': 'combat-choice', 'segment': 'combat-loop'},
                {'id': 'dialogue-choice', 'segment': 'dialogue-loop'}],
 'segments': [{'id': 'explore-loop',
               'theme': 'lantern',
               'tempo': 'four-bars-120',
               'storage': 'streaming',
               'layers': {'first': 0, 'count': 4},
               'cues': {'first': 0, 'count': 2},
               'loop_start': 0,
               'loop_end': 384000},
              {'id': 'tension-loop',
               'theme': 'lantern',
               'tempo': 'four-bars-120',
               'storage': 'streaming',
               'layers': {'first': 4, 'count': 4},
               'cues': {'first': 2, 'count': 2},
               'loop_start': 0,
               'loop_end': 384000},
              {'id': 'combat-loop',
               'theme': 'lantern',
               'tempo': 'four-bars-120',
               'storage': 'streaming',
               'layers': {'first': 8, 'count': 4},
               'cues': {'first': 4, 'count': 2},
               'loop_start': 0,
               'loop_end': 384000},
              {'id': 'dialogue-loop',
               'theme': 'lantern',
               'tempo': 'four-bars-120',
               'storage': 'streaming',
               'layers': {'first': 12, 'count': 4},
               'cues': {'first': 6, 'count': 2},
               'loop_start': 0,
               'loop_end': 384000}],
 'layers': [{'id': 'explore-harmony-layer',
             'segment': 'explore-loop',
             'sound': 'explore-harmony',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'explore-bass-layer',
             'segment': 'explore-loop',
             'sound': 'explore-bass',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'explore-motif-layer',
             'segment': 'explore-loop',
             'sound': 'explore-motif',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'explore-percussion-layer',
             'segment': 'explore-loop',
             'sound': 'explore-percussion',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'tension-harmony-layer',
             'segment': 'tension-loop',
             'sound': 'tension-harmony',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'tension-bass-layer',
             'segment': 'tension-loop',
             'sound': 'tension-bass',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'tension-motif-layer',
             'segment': 'tension-loop',
             'sound': 'tension-motif',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'tension-percussion-layer',
             'segment': 'tension-loop',
             'sound': 'tension-percussion',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'combat-harmony-layer',
             'segment': 'combat-loop',
             'sound': 'combat-harmony',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'combat-bass-layer',
             'segment': 'combat-loop',
             'sound': 'combat-bass',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'combat-motif-layer',
             'segment': 'combat-loop',
             'sound': 'combat-motif',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'combat-percussion-layer',
             'segment': 'combat-loop',
             'sound': 'combat-percussion',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'dialogue-harmony-layer',
             'segment': 'dialogue-loop',
             'sound': 'dialogue-harmony',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'dialogue-bass-layer',
             'segment': 'dialogue-loop',
             'sound': 'dialogue-bass',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'dialogue-motif-layer',
             'segment': 'dialogue-loop',
             'sound': 'dialogue-motif',
             'bus': 'music',
             'gain_db': 0,
             'required': True},
            {'id': 'dialogue-percussion-layer',
             'segment': 'dialogue-loop',
             'sound': 'dialogue-percussion',
             'bus': 'music',
             'gain_db': 0,
             'required': True}],
 'cues': [{'id': 'explore-entry', 'segment': 'explore-loop', 'kind': 'entry', 'tick': 0},
          {'id': 'explore-exit',
           'segment': 'explore-loop',
           'kind': 'exit',
           'tick': 3840,
           'tail_frames': 6000},
          {'id': 'tension-entry', 'segment': 'tension-loop', 'kind': 'entry', 'tick': 0},
          {'id': 'tension-exit',
           'segment': 'tension-loop',
           'kind': 'exit',
           'tick': 3840,
           'tail_frames': 6000},
          {'id': 'combat-entry', 'segment': 'combat-loop', 'kind': 'entry', 'tick': 0},
          {'id': 'combat-exit',
           'segment': 'combat-loop',
           'kind': 'exit',
           'tick': 3840,
           'tail_frames': 6000},
          {'id': 'dialogue-entry', 'segment': 'dialogue-loop', 'kind': 'entry', 'tick': 0},
          {'id': 'dialogue-exit',
           'segment': 'dialogue-loop',
           'kind': 'exit',
           'tick': 3840,
           'tail_frames': 6000}],
 'fills': [{'id': 'scene-unused-zero-step',
            'source_exit': 'dialogue-exit',
            'target_entry': 'explore-entry',
            'steps': {'first': 0, 'count': 0}}],
 'transitions': [{'id': 'explore-to-tension',
                  'authored_order': 0,
                  'from': 'explore',
                  'to': 'tension',
                  'selector': 'tension-fixed',
                  'source_exit': 'explore-exit',
                  'target_entry': 'tension-entry',
                  'sync': 'authored_exit_cue',
                  'fallback': 'reject',
                  'compatibility': 24,
                  'fade_ticks': 240,
                  'overlap_frames': 6000,
                  'paths': {'first': 0, 'count': 1}},
                 {'id': 'tension-to-combat',
                  'authored_order': 1,
                  'from': 'tension',
                  'to': 'combat',
                  'selector': 'combat-fixed',
                  'source_exit': 'tension-exit',
                  'target_entry': 'combat-entry',
                  'sync': 'authored_exit_cue',
                  'fallback': 'reject',
                  'compatibility': 24,
                  'fade_ticks': 240,
                  'overlap_frames': 6000,
                  'paths': {'first': 1, 'count': 1}},
                 {'id': 'combat-to-dialogue',
                  'authored_order': 2,
                  'from': 'combat',
                  'to': 'dialogue',
                  'selector': 'dialogue-fixed',
                  'source_exit': 'combat-exit',
                  'target_entry': 'dialogue-entry',
                  'sync': 'authored_exit_cue',
                  'fallback': 'reject',
                  'compatibility': 24,
                  'fade_ticks': 240,
                  'overlap_frames': 6000,
                  'paths': {'first': 2, 'count': 1}},
                 {'id': 'dialogue-to-explore',
                  'authored_order': 3,
                  'from': 'dialogue',
                  'to': 'explore',
                  'selector': 'explore-fixed',
                  'source_exit': 'dialogue-exit',
                  'target_entry': 'explore-entry',
                  'sync': 'authored_exit_cue',
                  'fallback': 'reject',
                  'compatibility': 24,
                  'fade_ticks': 240,
                  'overlap_frames': 6000,
                  'paths': {'first': 3, 'count': 1}}],
 'transition_paths': [{'id': 'explore-to-tension-direct',
                       'transition': 'explore-to-tension',
                       'source_exit': 'explore-exit',
                       'target_entry': 'tension-entry',
                       'handoff': 'continuous'},
                      {'id': 'tension-to-combat-direct',
                       'transition': 'tension-to-combat',
                       'source_exit': 'tension-exit',
                       'target_entry': 'combat-entry',
                       'handoff': 'continuous'},
                      {'id': 'combat-to-dialogue-direct',
                       'transition': 'combat-to-dialogue',
                       'source_exit': 'combat-exit',
                       'target_entry': 'dialogue-entry',
                       'handoff': 'continuous'},
                      {'id': 'dialogue-to-explore-direct',
                       'transition': 'dialogue-to-explore',
                       'source_exit': 'dialogue-exit',
                       'target_entry': 'explore-entry',
                       'handoff': 'continuous'}]}

# Frozen external two-cycle scenario; the shared typed host owns parsing/receipts.
EXPECTED_SCRIPT = {'schema': 'bugu.sme.scene-cycle-script/v1',
 'actions': [{'action_id': 1,
              'at_frame': 0,
              'deadline_frame': 16384,
              'operation': 'start',
              'scene': 'explore',
              'expected': 'executed'},
             {'action_id': 2,
              'at_frame': 49152,
              'deadline_frame': 169216,
              'operation': 'state',
              'scene': 'tension',
              'expected': 'executed'},
             {'action_id': 3,
              'at_frame': 145152,
              'deadline_frame': 265216,
              'operation': 'state',
              'scene': 'combat',
              'expected': 'executed'},
             {'action_id': 4,
              'at_frame': 241152,
              'deadline_frame': 361216,
              'operation': 'state',
              'scene': 'dialogue',
              'expected': 'executed'},
             {'action_id': 5,
              'at_frame': 337152,
              'deadline_frame': 457216,
              'operation': 'state',
              'scene': 'explore',
              'expected': 'executed'},
             {'action_id': 6,
              'at_frame': 433152,
              'deadline_frame': 553216,
              'operation': 'state',
              'scene': 'tension',
              'expected': 'executed'},
             {'action_id': 7,
              'at_frame': 529152,
              'deadline_frame': 649216,
              'operation': 'state',
              'scene': 'combat',
              'expected': 'executed'},
             {'action_id': 8,
              'at_frame': 625152,
              'deadline_frame': 745216,
              'operation': 'state',
              'scene': 'dialogue',
              'expected': 'executed'},
             {'action_id': 9,
              'at_frame': 721152,
              'deadline_frame': 841216,
              'operation': 'state',
              'scene': 'explore',
              'expected': 'executed'},
             {'action_id': 10,
              'at_frame': 819200,
              'deadline_frame': 870144,
              'operation': 'stop',
              'scene': None,
              'expected': 'executed'}]}
EXPECTED_SCRIPT_SCHEMA = {'$schema': 'https://json-schema.org/draft/2020-12/schema',
 'title': 'Bounded persistent four-state streamed scene cycle script v1',
 'description': 'Success-path Control script; no arbitrary runtime commands or complete replay '
                'claim. Parser is authoritative for cross-field and bank identity constraints.',
 'type': 'object',
 'additionalProperties': False,
 'required': ['schema', 'actions'],
 'properties': {'schema': {'const': 'bugu.sme.scene-cycle-script/v1'},
                'actions': {'type': 'array',
                            'minItems': 6,
                            'maxItems': 16,
                            'items': {'type': 'object',
                                      'additionalProperties': False,
                                      'required': ['action_id',
                                                   'at_frame',
                                                   'deadline_frame',
                                                   'operation',
                                                   'scene',
                                                   'expected'],
                                      'properties': {'action_id': {'type': 'integer',
                                                                   'minimum': 1,
                                                                   'maximum': 16},
                                                     'at_frame': {'type': 'integer',
                                                                  'minimum': 0,
                                                                  'maximum': 1048576,
                                                                  'multipleOf': 256},
                                                     'deadline_frame': {'type': 'integer',
                                                                        'minimum': 256,
                                                                        'maximum': 1048576,
                                                                        'multipleOf': 256},
                                                     'operation': {'enum': ['start',
                                                                            'state',
                                                                            'stop']},
                                                     'scene': {'enum': ['explore',
                                                                        'tension',
                                                                        'combat',
                                                                        'dialogue',
                                                                        None]},
                                                     'expected': {'const': 'executed'}},
                                      'allOf': [{'if': {'properties': {'operation': {'const': 'stop'}},
                                                        'required': ['operation']},
                                                 'then': {'properties': {'scene': {'type': 'null'}}},
                                                 'else': {'properties': {'scene': {'type': 'string',
                                                                                   'enum': ['explore',
                                                                                            'tension',
                                                                                            'combat',
                                                                                            'dialogue']}}}}]},
                            'anyOf': [{'minItems': 6, 'maxItems': 6},
                                      {'minItems': 10, 'maxItems': 10},
                                      {'minItems': 14, 'maxItems': 14}]}},
 '$comment': 'Byte cap 16384 enforced before parsing. Additional semantic checks: admitted bank '
             'catalog has four unique valid typed states; action_id equals index+1; first is start '
             'of catalog state0 at frame0; middle operations follow exactly one outgoing cycle '
             'edge; last is stop after 1..3 complete cycles; at_frame <= subsequent at_frame; '
             'at_frame < deadline_frame. Every accepted/executed receipt must match actual '
             'returned ticket/bank. Each state execution must settle through the actual facade '
             'observation with outgoing group/window retirement before the next submission; stop '
             'must observe actual drain. These are not expressible as general JSON Schema '
             'cross-field comparisons and remain mandatory parser/host/runtime checks.'}


def strict_json(data):
    def unique(pairs):
        result = {}
        for key, value in pairs:
            require(key not in result, 'duplicate JSON field')
            result[key] = value
        return result
    return json.loads(data, object_pairs_hook=unique)


def validate_script(script, schema):
    # Exact authored asset check, not execution or a substitute for the host's
    # semantic preflight and real acceptance/terminal/settlement observations.
    require(script == EXPECTED_SCRIPT, 'exact external two-cycle scenario')
    require(schema == EXPECTED_SCRIPT_SCHEMA, 'exact script schema')
    return {'runtime_executed': False, 'actions': len(script['actions'])}


def typed_platform_hash(project):
    # Current schema.Tables named records before platforms, declaration order.
    order = ('sounds','states','parameters','contexts','themes','segments','selectors','layers',
             'transitions','tempos','cues','fills','stingers','logic','curves','buses',
             'sidechains','acoustic_profiles')
    names = [r['id'] for t in order for r in project.get(t, [])]
    require(len(names) == len(set(names)) == 60, 'platform name-index')
    require(project['profile'] not in names and not project.get('strings'), 'platform interning')
    stable_id = 14695981039346656037
    for byte in project['profile'].encode():
        stable_id = ((stable_id ^ byte) * 1099511628211) & ((1 << 64) - 1)
    return digest(b'BUGU-VOICE-PLATFORM-BINDING-V1' + b''.join(struct.pack('<Q', x)
        for x in (stable_id, len(names), *base.PLATFORM_FIELDS.values())))


def validate_project(project):
    require(project == EXPECTED_PROJECT, 'exact four-state streaming cycle source graph')
    require(project['platforms'][0]['profile_hash'] == typed_platform_hash(project), 'typed platform hash')
    require(all(s['storage'] == 'streaming' for s in project['segments']), 'actual streaming declarations')
    require(all(t['overlap_frames'] == 6000 <= 7168 for t in project['transitions']), 'direct-only high-frame bound')
    return {'pending_producer_tables': ['strings','string_data','codecs','import_policies',
            'import_reports','quality_reports','blob','beats','bars','anchors','tempo_meters',
            'tempo_queries','tempo_tick_frames'], 'compiler_executed': False}


def verify_source(repository=REPOSITORY):
    audited = base.verify_source(repository)
    raw = direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)
    manifest = json.loads(raw)
    require(manifest['schema'] == 'bugu.sme.owned-scene-cycle-source-package/v1', 'manifest schema')
    require(manifest['budget_bytes'] == SOURCE_BUDGET and manifest['staged_budget_bytes'] == STAGED_BUDGET
            and manifest['audio_bytes'] == AUDIO_BYTES and manifest['decoded_bytes'] == DECODED_BYTES, 'budget mismatch')
    require(manifest['required_directories'] == list(REQUIRED_DIRECTORIES), 'directories')
    require(manifest['generated_bank_sha256'] is None and manifest['runtime_verified'] is False, 'pending generation')
    sources = {}; total = len(raw)
    allowed = {RELATIVE + '/' + n for n in SOURCE_NAMES}
    for row in manifest['files']:
        path = row['path']; require(path in allowed and path not in sources, 'source inventory')
        data = direct.read_file(repository / path, SOURCE_BUDGET)
        direct.check_record(row, data); sources[path] = data; total += len(data)
    require(set(sources) == allowed and total == manifest['package_bytes'] and total <= SOURCE_BUDGET, 'source bytes/inventory')
    dependencies = {BASE_RELATIVE + '/' + n for n in ('materialize.py','stream-project.toml','source-package-v1.json')}
    dependencies.update(('examples/sme/LICENSES/assets.toml','examples/sme/LICENSES/NOTICE.md','LICENSE'))
    seen = set()
    for row in manifest['pinned_dependencies']:
        path = row['path']; require(path in dependencies and path not in seen, 'dependency inventory')
        seen.add(path); direct.check_record(row, direct.read_file(repository / path, SOURCE_BUDGET))
    require(seen == dependencies, 'missing dependency')
    selected = [a for n in SELECTED for a in audited['foundation']['assets'] if a['logical_id'] == n]
    require(len(selected) == 16 and selected == manifest['selected_assets'], 'source asset inventory')
    require(sum(a['bytes'] for a in selected) == AUDIO_BYTES and all(a['bytes'] == 768044 and a['frames'] == 384000 and a['license'] == 'MIT' for a in selected), 'source format/license budget')
    project = tomllib.loads(sources[RELATIVE + '/project.toml'].decode())
    validate_project(project)
    for sound, asset in zip(project['sounds'], selected):
        require(sound['id'] == asset['logical_id'] and sound['source_import']['source_hash'] == asset['sha256'], 'source identity')
    script = strict_json(sources[RELATIVE + '/scene-script-v1.json'])
    schema = strict_json(sources[RELATIVE + '/schema-v1.json'])
    validate_script(script, schema)
    contract = json.loads(sources[RELATIVE + '/SOURCE-CONTRACT.json'])
    require(contract['platform_sha256'] == typed_platform_hash(project) and contract['generation'] == 207
            and contract['source_audio_bytes'] == AUDIO_BYTES and contract['decoded_reference_bytes'] == DECODED_BYTES
            and contract['generated_bank_sha256'] is None, 'contract identity/budget')
    return dict(manifest=manifest, sources=sources, selected=selected, foundation=audited['foundation'], project=project, script=script, script_schema=schema)


def create_directories(root_fd):
    for name in REQUIRED_DIRECTORIES:
        os.mkdir(name, dir_fd=root_fd)
        fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=root_fd)
        try:
            require(stat.S_ISDIR(os.fstat(fd).st_mode), 'required directory type')
        finally:
            os.close(fd)


def verify_directories(output):
    for name in REQUIRED_DIRECTORIES:
        with direct.directory(Path(output) / name) as fd:
            require(stat.S_ISDIR(os.fstat(fd).st_mode), 'required directory type')
            if name == 'markers': require(not os.listdir(fd), 'markers must be empty')


def materialize(audio_dir, output_dir, repository=REPOSITORY):
    checked = verify_source(repository)
    # Reuse already-generated original19 WAVs; this routine never synthesizes.
    audio = direct.read_audio(audio_dir, checked['foundation']['assets'])
    payload = {name: checked['sources'][RELATIVE + '/' + name]
               for name in ('project.toml', 'scene-script-v1.json', 'schema-v1.json')}
    for asset in checked['selected']:
        name = 'audio/' + asset['logical_id'] + '.wav'
        base.verify_wav(audio[name], asset); payload[name] = audio[name]
    for name in ('LICENSE', 'examples/sme/LICENSES/assets.toml', 'examples/sme/LICENSES/NOTICE.md'):
        payload[name.removeprefix('examples/sme/')] = direct.read_file(repository / name, SOURCE_BUDGET)
    require(sum(len(v) for k, v in payload.items() if k.endswith('.wav')) == AUDIO_BYTES, 'audio bytes')
    receipt = dict(schema='bugu.sme.owned-scene-cycle-materialization/v1', source_package_sha256=digest(direct.read_file(repository / RELATIVE / 'source-package-v1.json', SOURCE_BUDGET)),
                   required_directories=list(REQUIRED_DIRECTORIES), staged_budget_bytes=STAGED_BUDGET, staged_bytes=0,
                   audio_bytes=AUDIO_BYTES, compiler_executed=False, runtime_executed=False, manifest_self_hash_excluded=True,
                   files=[dict(path=k, bytes=len(v), sha256=digest(v)) for k, v in sorted(payload.items())])
    while True:
        encoded = encoded_json(receipt); size = sum(map(len, payload.values())) + len(encoded)
        if receipt['staged_bytes'] == size: break
        receipt['staged_bytes'] = size
    require(size <= STAGED_BUDGET, 'staging budget')
    payload['materialization-v1.json'] = encoded
    absolute, parts = direct.path_parts(output_dir); require(len(parts) > 1, 'explicit output parent required')
    parent = ('/' if absolute else '') + '/'.join(parts[:-1])
    with direct.directory(parent) as parent_fd:
        os.mkdir(parts[-1], dir_fd=parent_fd)
        root_fd = os.open(parts[-1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
        try:
            create_directories(root_fd)
            for name, data in sorted(payload.items()): direct.write_at(root_fd, name, data)
        finally:
            os.close(root_fd)
    verify_directories(output_dir)
    for name, data in payload.items():
        require(direct.read_file(Path(output_dir) / name, max(1, len(data))) == data, 'copy readback mismatch')
    return receipt


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--verify-source-only', action='store_true')
    parser.add_argument('--audio-dir'); parser.add_argument('--output-dir')
    args = parser.parse_args()
    try:
        if args.verify_source_only:
            require(args.audio_dir is None and args.output_dir is None, 'source-only arguments')
            checked = verify_source()
            result = dict(source_contract='passed', source_bytes=checked['manifest']['package_bytes'], compiler_executed=False, runtime_executed=False)
        else:
            require(args.audio_dir is not None and args.output_dir is not None, 'audio/output required')
            result = materialize(args.audio_dir, args.output_dir)
        print(json.dumps(result)); return 0
    except (ValueError, KeyError, TypeError, OSError, wave.Error) as error:
        print('owned-scene-cycle materialization failed: ' + str(error), file=sys.stderr); return 1

if __name__ == '__main__':
    raise SystemExit(main())
