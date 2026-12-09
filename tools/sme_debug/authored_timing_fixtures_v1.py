#!/usr/bin/env python3
"""Generate new synthetic CC0 raw author inputs; no compiler/native invocation.
CONFIG NEW_ROOT. Requires separate permission even though this writes files only.
The config supplies a hash-sealed, uninitialized four-state creator template.
"""
import copy, hashlib, json, math, os, pathlib, struct, sys, tomllib, re
from authored_timing_reference_v1 import AuthoredTiming, require, stable_id
P=pathlib.Path

def sha(b): return hashlib.sha256(b).hexdigest()

# This is a bounded independent mirror, not proof of a native parse. The normal
# publisher must still parse and reject any platformHash mismatch. These pins
# make Tables order, Named interning and Platform field/default drift fail closed.
PLATFORM_SOURCE_PINS = {
    'src/assets/music_schema.zig':'cd6c9b442a4998ee4a2f80239f2474db1cc5300799bd58a2230169e8b85cd325',
    'tools/sme_compiler/schema.zig':'790a3f291d746c844dc28040cc63bc3f71233bc3190d255458ae5134b31ff862',
    'src/mixer/virtual_voice.zig':'4105987efa7bf2e320de62da43a6a2224aa484ba1e1459aa34e7b86c17a5073d',
}
PLATFORM_DEFAULTS = [
    ('resident_limit_bytes',64,16777216),('max_bank_bytes',64,268435456),
    ('max_blob_bytes',64,201326592),('max_chunk_bytes',64,4194304),
    ('max_table_records',32,65536),('max_grid_entries',32,1048576),
    ('max_tempo_spans',32,65536),('max_logic_instructions',32,4096),
    ('max_logic_stack',16,64),('max_planner_phases',16,64),
    ('max_planner_candidates',32,4096),('max_fill_steps',16,16),
    ('max_required_chunks',16,256),('planner_minimum_window_frames',32,512),
]

def schema_struct_body(schema,name):
    match=re.search(r'pub const '+name+r' = struct \{',schema)
    if match is None:return None
    depth=1;start=match.end()
    for end in range(start,len(schema)):
        if schema[end]=='{':depth+=1
        elif schema[end]=='}':depth-=1
        if depth==0:return schema[start:end]
    raise ValueError('unterminated pinned schema struct '+name)

def platform_binding(source_bytes):
    """Reparse final TOML, mirror pinned Named interning, hash numeric fields.
    Explicit strings are excluded from this fixture helper rather than silently
    mishandled. Native schema/sourcePlatform remains the publication authority.
    """
    repository=P(__file__).resolve().parents[2]
    for name,expected in PLATFORM_SOURCE_PINS.items():
        require(sha((repository/name).read_bytes())==expected,'platform mirror source drift: '+name)
    schema=(repository/'src/assets/music_schema.zig').read_text()
    doc=tomllib.loads(source_bytes.decode());require(not doc.get('strings'),'explicit strings outside fixture mirror')
    order=re.findall(r'^    (\w+): \[\]const (\w+) =',schema_struct_body(schema,'Tables'),re.M)
    require(order and any(name=='platforms' for name,_ in order),'schema table order')
    fields=re.findall(r'^    (\w+): u(16|32|64) =',schema_struct_body(schema,'Platform'),re.M)
    require(fields==[(name,str(bits)) for name,bits,_ in PLATFORM_DEFAULTS],'platform field order/width drift')
    intern={};trace=[];platform_index=None
    for table,kind in order:
        if table=='strings':continue
        rows=doc.get(table,[])
        if not rows:continue
        require(type(rows) is list,'source table array')
        record_body=schema_struct_body(schema,kind)
        named=record_body is not None and re.search(r'\bkey: Named\s*=',record_body) is not None
        if named:
            for row in rows:
                name=row['id'];require(type(name) is str and name and '\x00' not in name,'named identity')
                if name not in intern:intern[name]=len(intern)
                trace.append({'table':table,'id':name,'name_index':intern[name]})
        if table=='platforms':
            require(len(rows)==1 and named,'one named platform');platform_index=intern[rows[0]['id']];break
    require(platform_index is not None,'platform present')
    platform=doc['platforms'][0]
    require(set(platform)<=set(name for name,_,_ in PLATFORM_DEFAULTS)|{'id','profile_hash'},'unknown platform fields')
    numeric=[]
    for name,bits,default in PLATFORM_DEFAULTS:
        value=platform.get(name,default);require(type(value) is int and 0<=value<2**bits,'platform numeric width')
        numeric.append({'field':name,'value':value,'used_default':name not in platform})
    key_id=int(stable_id(platform['id']),16)
    payload=b'BUGU-VOICE-PLATFORM-BINDING-V1'+struct.pack('<QQ',key_id,platform_index)+b''.join(struct.pack('<Q',x['value']) for x in numeric)
    return {'schema':'bugu.sme.independent-platform-binding-mirror/v1','scope':'Python mirror; native publisher parse/sourcePlatform remains authoritative','source_sha256':sha(source_bytes),'implementation_pins':PLATFORM_SOURCE_PINS,'key_id':f'{key_id:016x}','key_name':platform_index,'intern_trace':trace,'numeric_fields':numeric,'declared_hash':platform.get('profile_hash'),'computed_hash':sha(payload)}

def put(p,v):
    with p.open('x') as f: json.dump(v,f,indent=2); f.write('\n')
def tree(root):
    require(not root.is_symlink() and not any(p.is_symlink() for p in root.rglob('*')), 'no symlinks')
    return {str(p.relative_to(root)):sha(p.read_bytes()) for p in sorted(root.rglob('*')) if p.is_file()}
def value(v):
    if type(v) is bool:return str(v).lower()
    if type(v) is str:return json.dumps(v,ensure_ascii=False)
    if type(v) is int:return str(v)
    if type(v) is float:
        require(math.isfinite(v),'finite TOML number');return repr(v)
    if type(v) is list:return '['+', '.join(value(x) for x in v)+']'
    if type(v) is dict:return '{'+', '.join(k+' = '+value(x) for k,x in v.items())+'}'
    raise ValueError('unsupported TOML value')
def toml(doc):
    lines=[]
    for k,v in doc.items():
        if isinstance(v,list) and v and isinstance(v[0],dict):
            for row in v:
                lines.extend(['', '[['+k+']]']);lines.extend(a+' = '+value(b) for a,b in row.items())
        else:lines.append(k+' = '+value(v))
    return ('\n'.join(lines)+'\n').encode()
def wav(samples):
    data=struct.pack('<'+'h'*len(samples),*samples)
    return b'RIFF'+struct.pack('<I',36+len(data))+b'WAVEfmt '+struct.pack('<IHHIIHH',16,1,1,48000,96000,2,16)+b'data'+struct.pack('<I',len(data))+data

def main():
    require(os.environ.get('BUGU_AUTHORED_TIMING_FIXTURES_APPROVED')=='four-raw-cases-no-native','separate preparation approval')
    require(len(sys.argv)==3,'CONFIG NEW_ROOT')
    c=json.loads(P(sys.argv[1]).read_text());template=P(c['templatePath']).resolve();root=P(sys.argv[2]).resolve();root.mkdir(mode=0o700)
    before=tree(template);require(before==c['templateFiles'],'template hash')
    require(not any((template/n).exists() for n in ['.sme-v3-history','author-spec.json','source-provenance-v3.json']),'raw creator template, not initialized authority')
    base=tomllib.loads((template/'project.toml').read_text());require(not base.get('author_metadata'),'no inherited composition metadata')
    require(len(base['sounds'])==16 and len(base['states'])==4 and len(base['segments'])==4 and len(base['layers'])==16,'four-state sixteen-stem template')
    names=[s['id'] for s in base['states']];require(base['initial_state']==names[0],'initial first state')
    cases=[]
    for label,bpms,loop_frames,exit_tick in [('A',[120,150,120],268800,9600),('B',[120,125,150,120],360960,13440)]:
        media={}
        for index,sound in enumerate(base['sounds']):
            # Deterministic distinguishable sine/harmonic voices, no user asset claims.
            period=96+8*index
            cycle=[round(700*math.sin(2*math.pi*k/period)+190*math.sin(4*math.pi*k/period)) for k in range(period)]
            media[sound['source']]=wav([cycle[k%period] for k in range(loop_frames)])
        overlay_audio=wav([round(23000*math.sin(2*math.pi*k/97)) for k in range(48000)])
        for enabled in [False,True]:
            case=root/(label+('-enabled' if enabled else '-bypass'));case.mkdir();raw=case/'raw';raw.mkdir();doc=copy.deepcopy(base)
            doc['tempos']=[{'id':'authored-clock','ppq':960,'spans':{'first':0,'count':len(bpms)},'loop_present':True,'loop_start_tick':0,'loop_end_tick':3840*len(bpms)}]
            doc['tempo_spans']=[{'id':f'authored-region-{i}','start_tick':3840*i,'end_tick':3840*(i+1),'start_milli_bpm':bpm*1000,'end_milli_bpm':bpm*1000,'curve':'constant','numerator':4,'denominator':4} for i,bpm in enumerate(bpms)]
            for key in ['tempo_meters','tempo_queries','tempo_tick_frames','anchors','beat_groups']:doc.pop(key,None)
            for sound in doc['sounds']:
                sound.pop('frames',None);data=media[sound['source']];sound['source_import']['source_hash']=sha(data);sound['source_import']['loop']={'start':0,'end':loop_frames,'play_count':0}
                dest=raw/sound['source'];require(not P(sound['source']).is_absolute() and '..' not in P(sound['source']).parts,'media relative path');dest.parent.mkdir(parents=True,exist_ok=True);dest.write_bytes(data)
            for segment in doc['segments']:segment.update(tempo='authored-clock',loop_start=0,loop_end=loop_frames);segment.pop('frames',None)
            for cue in doc['cues']:
                cue.pop('frame',None);cue['tick']=0 if cue['kind']=='entry' else exit_tick
                if cue['kind']=='exit':cue['tail_frames']=6000
            selectors={s['id']:s['selector'] for s in doc['states']}
            selector_rows={row['id']:row for row in doc['selectors']}
            segments={s['id']:doc['candidates'][selector_rows[s['selector']]['candidates']['first']]['segment'] for s in doc['states']}
            cue_by={(q['segment'],q['kind']):q['id'] for q in doc['cues']}
            edges=[];paths=[]
            for i,(fr,to) in enumerate([(0,1),(1,0),(0,2),(2,3),(3,0)]):
                edge=copy.deepcopy(base['transitions'][0]);edge.update(id=f'authored-edge-{i}',authored_order=i,**{'from':names[fr],'to':names[to]},selector=selectors[names[to]],source_exit=cue_by[(segments[names[fr]],'exit')],target_entry=cue_by[(segments[names[to]],'entry')],fade_ticks=240,overlap_frames=6000,paths={'first':i,'count':1})
                edges.append(edge);paths.append({'id':f'authored-path-{i}','transition':edge['id'],'source_exit':edge['source_exit'],'target_entry':edge['target_entry'],'handoff':'continuous'})
            doc['transitions']=edges;doc['transition_paths']=paths
            overlay={'schema':'bugu.sme.stinger-overlay-author/v1','stinger_id':'00000000000a7101','source_path':'authored-overlay.wav','audio_sha256':sha(overlay_audio),'frames':48000,'sync':'next_beat'}
            dsp={'schema':'bugu.sme.fixed-sidechain-author/v1','profile':'v3_stinger_fixed_bus_sidechain_v1','music_gain_db':-3,'sidechain_enabled':enabled}
            doc['author_metadata']=[{'id':k,'optional':True,'value':json.dumps(v,separators=(',',':'))} for k,v in [('bugu.stinger-overlay.v1',overlay),('bugu.fixed-sidechain.v1',dsp)]]
            binding=platform_binding(toml(doc));doc['platforms'][0]['profile_hash']=binding['computed_hash']
            source=toml(doc);final_binding=platform_binding(source);require(final_binding['declared_hash']==final_binding['computed_hash'],'final serialized platform binding')
            put(case/'platform-binding.json',{'before':binding,'after':final_binding})
            (raw/'project.toml').write_bytes(source);(raw/'authored-overlay.wav').write_bytes(overlay_audio)
            policy={'schema':'bugu.sme.authored-scene-policy/v1','max_regions':8,'max_source_frames':384000};put(raw/'authored-policy.json',policy)
            expected=AuthoredTiming(source).expectation();require(expected['loop_frames']==loop_frames,'independent generated media duration')
            put(case/'expected-timing.json',expected);put(case/'expected-route.json',[names[0],names[1],names[0]])
            rights=[{'path':name,'sha256':sha(data),'bytes':len(data),'license':'CC0-1.0','source':'original deterministic synthetic qualification PCM generated by authored_timing_fixtures_v1.py; not user media'} for name,data in {**media,'authored-overlay.wav':overlay_audio}.items()]
            put(case/'media-rights.json',{'generator_sha256':sha(P(__file__).read_bytes()),'assets':rights})
            cases.append({'shape':label,'enabled':enabled,'path':str(raw),'files':tree(raw),'expectedTiming':str(case/'expected-timing.json'),'expectedRoute':str(case/'expected-route.json'),'expectedTimingSha256':sha((case/'expected-timing.json').read_bytes()),'expectedRouteSha256':sha((case/'expected-route.json').read_bytes()),'musicGainDb':-3})
    require(tree(template)==before,'original raw template unchanged')
    put(root/'fixtures.json',{'cases':cases,'nativeCalls':0,'template':c,'generatorSha256':sha(P(__file__).read_bytes())})

if __name__=='__main__':main()
