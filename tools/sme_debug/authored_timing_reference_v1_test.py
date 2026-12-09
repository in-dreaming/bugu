"""Pure reference tests. These never execute native tools or synthesize runtime receipts."""
import copy
from fractions import Fraction
import unittest
from authored_timing_reference_v1 import AuthoredTiming,round_even
from authored_timing_fixtures_v1 import toml

def source(bpms,frames,exit_tick):
    return {'schema':'bugu.music.source/v1','tempos':[{'id':'clock','ppq':960,'spans':{'first':0,'count':len(bpms)},'loop_present':True,'loop_start_tick':0,'loop_end_tick':3840*len(bpms)}],
            'tempo_spans':[{'id':str(i),'start_tick':3840*i,'end_tick':3840*(i+1),'start_milli_bpm':b*1000,'end_milli_bpm':b*1000} for i,b in enumerate(bpms)],
            'segments':[{'id':'scene','tempo':'clock','loop_start':0,'loop_end':frames}],
            'cues':[{'id':'entry','segment':'scene','kind':'entry','tick':0},{'id':'exit','segment':'scene','kind':'exit','tick':exit_tick,'tail_frames':6000}]}

class IndependentTimingTests(unittest.TestCase):
    def test_shape_a(self):
        t=AuthoredTiming(toml(source([120,150,120],268800,9600)))
        self.assertEqual([t.frame(x) for x in [0,3839,3840,3841,7679,7680,7681,9600,9840,11520]],[0,95975,96000,96020,172780,172800,172825,220800,226800,268800])
        self.assertEqual(len(t.ticks()),11521)
    def test_shape_b(self):
        t=AuthoredTiming(toml(source([120,125,150,120],360960,13440)))
        self.assertEqual([t.frame(x) for x in [0,3840,7680,11520,13440,13680,15360]],[0,96000,188160,264960,312960,318960,360960])
        self.assertEqual(len(t.ticks()),15361)
    def test_exact_ties(self):
        self.assertEqual([round_even(Fraction(x,2)) for x in [1,3,5,7]],[0,2,2,4])
    def test_start_deadline_extremes(self):
        t=AuthoredTiming(toml(source([120,150,120],268800,9600)))
        for origin in [0,640,16384]:self.assertEqual(t.strict_next(65536+128,origin),(origin+72000,2880))
    def test_no_accumulated_rounding(self):
        value=sum([Fraction(1,3)]*5,Fraction(0))
        self.assertEqual(round_even(value),2);self.assertEqual(sum(round_even(Fraction(1,3)) for _ in range(5)),0)
    def test_source_rejections(self):
        good=source([120,150,120],268800,9600)
        for mutate in [lambda s:s['tempo_spans'][1].update(start_tick=3841),lambda s:s['tempo_spans'][1].update(start_tick=3839),lambda s:s['tempo_spans'][1].update(end_milli_bpm=160000),lambda s:s['tempo_spans'][1].update(numerator=6),lambda s:s['cues'][1].update(tick=7680),lambda s:s['cues'][1].update(frame=220800),lambda s:s.update(tempo_queries=[{'fake':1}]),lambda s:s['segments'][0].update(loop_end=268799)]:
            bad=copy.deepcopy(good);mutate(bad)
            with self.assertRaises(ValueError):AuthoredTiming(toml(bad))

if __name__=='__main__':unittest.main()
