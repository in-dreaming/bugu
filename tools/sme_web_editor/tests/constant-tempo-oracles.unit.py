#!/usr/bin/env python3
"""Pure defensive oracle tests. No native commands, subprocesses or product imports.
Run after authorized apply: python3 constant-tempo-oracles.unit.py
"""
import copy,importlib.util,sys,unittest
from pathlib import Path
sys.dont_write_bytecode=True
spec=importlib.util.spec_from_file_location('tempo_oracle',Path(__file__).with_name('constant-tempo-workflow.oracles.py'))
oracle=importlib.util.module_from_spec(spec);spec.loader.exec_module(oracle)

def fixture(bpm=128):
    f=oracle.facts(bpm)
    p={'tempos':[dict(id='tempo',ppq=960,spans={'first':0,'count':1},loop_present=True,loop_start_tick=0,loop_end_tick=15360)],'tempo_spans':[dict(id='span',end_tick=15360,start_milli_bpm=bpm*1000,end_milli_bpm=bpm*1000,numerator=4,denominator=4)],'segments':[],'sounds':[],'cues':[],'transitions':[]}
    for i in range(4):
        p['segments'].append(dict(id=f'segment-{i}',tempo='tempo',loop_start=0,loop_end=f['loop_frames'],storage='streaming'))
        p['cues'] += [dict(segment=f'segment-{i}',kind='entry',tick=0),dict(segment=f'segment-{i}',kind='exit',tick=3840,tail_frames=6000)]
        p['transitions'].append(dict(fade_ticks=f['fade_ticks'],overlap_frames=6000,sync='authored_exit_cue',fallback='reject'))
    for i in range(16):p['sounds'].append(dict(layout='mono',channels=1,channel_mask=4,source_import=dict(source_rate_hz=48000,source_layout='mono',source_channel_mask=4,loop=dict(start=0,end=f['loop_frames'],play_count=0),markers=[])))
    return p,[{'sound':f'sound-{i}'} for i in range(16)]
class OracleDefenses(unittest.TestCase):
    def test_valid_all_five_profiles(self):
        for bpm in (120,125,128,144,150):
            with self.subTest(bpm=bpm):p,intent=fixture(bpm);oracle.source_timing(p,bpm,intent)
    def test_intended_sources_exact_sixteen(self):
        p,intent=fixture()
        for wrong in (intent[:-1],intent+[{'sound':'extra'}],intent[:-1]+[intent[0]]):
            with self.subTest(size=len(wrong)):
                with self.assertRaises(AssertionError):oracle.source_timing(p,128,wrong)
    def test_tempo_authority_contradictions(self):
        p,intent=fixture()
        cases=[('tempos','ppq',480),('tempos','pickup_ticks',1),('tempos','loop_end_tick',15359),('tempos','rounding','floor'),('tempos','anchors',{'first':0,'count':1}),('tempo_spans','start_milli_bpm',125000),('tempo_spans','end_milli_bpm',150000),('tempo_spans','curve','linear_seconds'),('tempo_spans','numerator',3),('tempo_spans','denominator',8),('segments','loop_end',384000),('transitions','fade_ticks',240),('transitions','overlap_frames',5999)]
        for table,key,value in cases:
            wrong=copy.deepcopy(p);wrong[table][0][key]=value
            with self.subTest(table=table,key=key):
                with self.assertRaises(AssertionError):oracle.source_timing(wrong,128,intent)
    def test_extra_span_anchor_and_sound_loop(self):
        p,intent=fixture()
        variants=[]
        wrong=copy.deepcopy(p);wrong['tempo_spans'].append(copy.deepcopy(wrong['tempo_spans'][0]));variants.append(wrong)
        wrong=copy.deepcopy(p);wrong['anchors']=[{'tick':1}];variants.append(wrong)
        wrong=copy.deepcopy(p);wrong['sounds'][0]['source_import']['loop']['end']=384000;variants.append(wrong)
        wrong=copy.deepcopy(p);wrong['cues'][1]['tail_frames']=5999;variants.append(wrong)
        for i,wrong in enumerate(variants):
            with self.subTest(case=i):
                with self.assertRaises(AssertionError):oracle.source_timing(wrong,128,intent)
    def test_projection_lengths_reject_truncation_and_extras(self):
        route=['a','b','c'];v={'occurrences':[{}]*3,'transitions':[{}]*2,'requests':[{}]*4};r={'stages':[{}]*3,'transitions':[{}]*2,'requests':[{}]*4}
        oracle.projection_lengths(v,r,route)
        for which,keys in [('projection',list(v)),('native',list(r))]:
            for key in keys:
                for delta in (-1,1):
                    left,right=copy.deepcopy(v),copy.deepcopy(r);obj=left if which=='projection' else right;obj[key]=[{}]*(len(obj[key])+delta)
                    with self.subTest(which=which,key=key,delta=delta):
                        with self.assertRaises(AssertionError):oracle.projection_lengths(left,right,route)
if __name__=='__main__':unittest.main()
