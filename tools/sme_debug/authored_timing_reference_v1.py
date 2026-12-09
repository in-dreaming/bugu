#!/usr/bin/env python3
"""Independent authored-source timing math; no compiler/runtime/clock imports.
Fraction carries the unrounded absolute cumulative origin across all regions.
Witness values are compared with predictions, never used to create predictions.
This qualification helper retains the reviewed A/B 240-tick/6000-frame fade gate;
it is not a general validator for every admitted endpoint BPM.
"""
from fractions import Fraction
import hashlib
import tomllib


def require(ok, message):
    if not ok:
        raise ValueError(message)


def integer(value, minimum=0, maximum=2**53-1):
    require(type(value) is int and minimum <= value <= maximum, 'bounded integer')
    return value


def round_even(value):
    require(value >= 0, 'negative time')
    quotient, remainder = divmod(value.numerator, value.denominator)
    doubled = 2 * remainder
    return quotient + (doubled > value.denominator or (doubled == value.denominator and quotient % 2 == 1))


def stable_id(name):
    value = 14695981039346656037
    for byte in name.encode('utf8'):
        value = ((value ^ byte) * 1099511628211) & ((1 << 64)-1)
    require(value != 0, 'zero stable identity')
    return f'{value:016x}'


class AuthoredTiming:
    def __init__(self, source_bytes):
        self.source_sha256 = hashlib.sha256(source_bytes).hexdigest()
        self.source = tomllib.loads(source_bytes.decode('utf8'))
        s = self.source
        for key in ['tempo_queries', 'tempo_tick_frames', 'anchors', 'beat_grid', 'bar_grid']:
            require(not s.get(key), 'authored compiler outputs or anchors are not admitted')
        require(len(s.get('tempos', [])) == 1, 'one authored tempo')
        tempo = s['tempos'][0]
        self.map_name = tempo['id']; self.map_id = stable_id(self.map_name)
        self.ppq = integer(tempo.get('ppq', 960)); require(self.ppq == 960, 'PPQ960')
        require(tempo.get('pickup_ticks', 0) == 0, 'no pickup')
        require(tempo.get('loop_present') in (True, 1), 'loop required')
        require(tempo.get('loop_start_tick', 0) == 0, 'zero loop origin')
        self.loop_tick = integer(tempo['loop_end_tick'], 1)
        rows = s.get('tempo_spans', [])
        require(1 <= len(rows) <= 8, 'region budget')
        require(tempo['spans'] == {'first': 0, 'count': len(rows)}, 'complete source region range')
        self.regions = []; tick = 0; exact = Fraction(0)
        for row in rows:
            start = integer(row.get('start_tick', 0)); end = integer(row['end_tick'], 1)
            b0 = integer(row.get('start_milli_bpm', 120000), 1000, 1000000)
            b1 = integer(row.get('end_milli_bpm', 120000), 1000, 1000000)
            require(start == tick and end > start and end % 3840 == 0, 'contiguous complete-bar region')
            require(b0 == b1 and row.get('curve', 'constant') == 'constant', 'constant region only')
            require(row.get('numerator', 4) == 4 and row.get('denominator', 4) == 4, 'unchanged4/4')
            for key in ['start_frame', 'end_frame']:
                require(row.get(key, 0) == 0, 'source cannot fabricate compiled frame endpoints')
            slope = Fraction(48000 * 60000, self.ppq * b0)
            self.regions.append({'start_tick': start, 'end_tick': end, 'milli_bpm': b0, 'origin': exact, 'slope': slope})
            exact += (end-start)*slope; tick = end
        require(tick == self.loop_tick and self.regions[0]['milli_bpm'] == self.regions[-1]['milli_bpm'], 'loop coverage and endpoint tempo')
        meters = s.get('tempo_meters', [])
        require(len(meters) <= 1, 'meter changes not admitted')
        if meters:
            require(tempo.get('meters') == {'first': 0, 'count': 1}, 'meter projection')
            meter = meters[0]
            require(meter.get('tick', 0) == 0 and meter.get('numerator', 4) == 4 and meter.get('denominator', 4) == 4, 'single4/4 meter')
            require(meter.get('groups', [1, 1, 1, 1]) == [1, 1, 1, 1], 'quarter groups')
        self.loop_frames = round_even(exact)
        require(0 < self.loop_frames <= 384000, 'source frame budget')
        self.cues = []
        segments = {row['id']: row for row in s.get('segments', [])}
        require(segments and len(segments)==len(s['segments']), 'unique source segments')
        cue_names=set()
        for segment in s.get('segments', []):
            require(segment['tempo'] == self.map_name, 'one shared map identity')
            require(segment.get('loop_start', 0) == 0 and segment['loop_end'] == self.loop_frames, 'media loop binding')
            require(segment.get('frames', 0) in (0, self.loop_frames), 'source media duration')
        for cue in s.get('cues', []):
            require(cue['segment'] in segments and cue['id'] not in cue_names, 'unique cue with real source segment')
            cue_names.add(cue['id'])
            at = integer(cue.get('tick', 0)); mapped = self.frame(at)
            require(cue.get('frame', 0) == 0, 'source cue frame must be compiler-derived')
            kind = cue['kind']
            if kind == 'entry': require(at == 0, 'entry0')
            else:
                require(kind == 'exit' and self.regions[-1]['start_tick'] < at < self.loop_tick, 'exit inside final region')
                require(at+240 <= self.loop_tick and self.frame(at+240)-mapped == 6000, 'mapped fade duration')
                require(cue.get('tail_frames', 0) >= 6000 and self.loop_frames-mapped >= cue['tail_frames'], 'retained tail')
            self.cues.append({'name': cue['id'], 'id': stable_id(cue['id']), 'segment': cue['segment'], 'kind': kind, 'tick': at, 'frame': mapped, 'tail_frames': cue.get('tail_frames', 0)})
        require(self.cues, 'authored cues required')
        for name in segments:
            require(sorted(q['kind'] for q in self.cues if q['segment']==name)==['entry','exit'], 'one entry and one exit per source segment')

    def exact(self, tick):
        integer(tick); require(tick <= self.loop_tick, 'tick beyond source map')
        for region in self.regions:
            if tick <= region['end_tick']:
                return region['origin'] + (tick-region['start_tick'])*region['slope']
        raise ValueError('map coverage')

    def frame(self, tick):
        return round_even(self.exact(tick))

    def ticks(self):
        return [self.frame(tick) for tick in range(self.loop_tick+1)]

    def grid(self, step):
        require(step in (960, 3840), 'typed quarter/bar grid')
        return [{'tick': t, 'frame': self.frame(t)} for t in range(0, self.loop_tick+1, step)]

    def strict_next(self, absolute_minimum, origin, step=960):
        # The candidate must meet the serial scheduler minimum; no rounded beat period accumulation.
        for row in self.grid(step):
            if row['tick'] < self.loop_tick and origin+row['frame'] >= absolute_minimum:
                return origin+row['frame'], row['tick']
        raise ValueError('next boundary requires unsupported loop seam')

    def source_audit(self):
        source=self.source
        sounds=[]
        for sound in source['sounds']:
            sounds.append({'id':stable_id(sound['id']),'source_sha256':sound['source_import']['source_hash']})
        selectors={row['id']:row for row in source['selectors']}
        states=[]
        for state in source['states']:
            selector=selectors[state['selector']];require(selector.get('kind','fixed')=='fixed' and selector['candidates']['count']==1,'fixed source selector')
            candidate=source['candidates'][selector['candidates']['first']]
            states.append({'id':stable_id(state['id']),'segment_id':stable_id(candidate['segment']),'selector_id':stable_id(state['selector'])})
        layers=[]
        for layer in source['layers']:
            gain=layer.get('gain_db',0);require(type(gain) is int and -60<=gain<=0,'authored integer gain')
            layers.append({'id':stable_id(layer['id']),'segment_id':stable_id(layer['segment']),'sound_id':stable_id(layer['sound']),'gain_db':gain,'source_start':layer.get('source_start',0)})
        edges=[]
        for edge in source['transitions']:
            paths=[p for p in source['transition_paths'] if p['transition']==edge['id']];require(len(paths)==1,'one source edge path')
            edges.append({'id':stable_id(edge['id']),'from_id':stable_id(edge['from']),'to_id':stable_id(edge['to']),'selector_id':stable_id(edge['selector']),'source_exit_id':stable_id(edge['source_exit']),'target_entry_id':stable_id(edge['target_entry']),'path_id':stable_id(paths[0]['id']),'authored_order':edge.get('authored_order',0),'compatibility':edge.get('compatibility',0),'fade_ticks':edge['fade_ticks'],'overlap_frames':edge['overlap_frames']})
        for rows in [sounds,states,layers,edges]:require(len({r['id'] for r in rows})==len(rows),'unique source stable identities')
        return {'initial_state_id':stable_id(source['initial_state']),'sounds':sounds,'states':states,'layers':layers,'edges':edges}

    def expectation(self):
        return {'schema': 'bugu.sme.independent-authored-timing/v1', 'source_sha256': self.source_sha256,
                'map_id': self.map_id, 'ppq': self.ppq, 'rounding': 'nearest_ties_even',
                'loop_tick': self.loop_tick, 'loop_frames': self.loop_frames,
                'regions': [{'start_tick': r['start_tick'], 'end_tick': r['end_tick'], 'milli_bpm': r['milli_bpm']} for r in self.regions],
                'source_audit': self.source_audit(), 'tick_frames': self.ticks(), 'beats': self.grid(960), 'bars': self.grid(3840), 'cues': self.cues}
