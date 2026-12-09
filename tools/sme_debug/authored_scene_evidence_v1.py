"""Strict source/package/reference checks for independent authored PCM qualification.
No production runner or clock is imported. Main wire adapter is separately reviewed.
"""
import array,hashlib,json,math,pathlib,re,struct,sys
from authored_timing_reference_v1 import AuthoredTiming,stable_id
DESCRIPTOR = 'bugu.fixed-sidechain-dsp/v1;rate=48000;buses=Music,Stinger,Master;channels=2;edges=Music>Master:1,Stinger>Master:1;detector=Stinger.post_bus.peak;peak=1;rms=1;threshold=-18;ratio=4;knee=0;attack=0;hold=0;release=0;lookahead=0;makeup=0;signal_cap=12;automation_cap=0;combined_cap=12;meter=4800;peak_weights=L1_R1_max_not_sum;mono_to_stereo=L0.70710678_R0.70710678;music_gain=authored_integer_db;sidechain_enabled=authored_bool;final_mixer_clip=minus1_plus1'
DSP_HASH = hashlib.sha256(DESCRIPTOR.encode()).hexdigest()

def require(condition, message):
    if not condition:
        raise ValueError(message)

def digest(data):
    return hashlib.sha256(data).hexdigest()

def strict_object(pairs):
    result = {}
    for key, value in pairs:
        require(key not in result, 'duplicate JSON field: ' + key)
        result[key] = value
    return result

def json_bytes(data):
    return json.loads(data, object_pairs_hook=strict_object, parse_constant=lambda value: (_ for _ in ()).throw(ValueError(value)))

def fields(value, names):
    require(type(value) is dict and set(value) == set(names), 'unexpected object fields')
    return value

def read(root, name, limit=16*1024*1024):
    parts = pathlib.PurePosixPath(name)
    require(not parts.is_absolute() and '..' not in parts.parts, 'unsafe relative path')
    candidate = root
    for part in parts.parts:
        candidate = candidate / part
        require(not candidate.is_symlink(), 'symlink input')
    require(candidate.is_file() and candidate.stat().st_size <= limit, 'input is not a bounded regular file')
    return candidate.read_bytes()

def sha(value):
    require(type(value) is str and re.fullmatch('[0-9a-f]{64}',value), 'invalid SHA256')
    return value

def identity(value):
    require(type(value) is str and re.fullmatch('[0-9a-f]{16}',value) and int(value,16)>0, 'invalid exact identity')
    return value

def number(value):
    require(type(value) is int and 0 <= value <= 2**53-1, 'invalid bounded integer')
    return value

def f32(value):
    return struct.unpack('<f',struct.pack('<f',value))[0]

def wave(data, channels):
    require(len(data)>=44 and data[:4]==b'RIFF' and data[8:16]==b'WAVEfmt ' and data[36:40]==b'data', 'unsupported canonical WAV')
    require(struct.unpack_from('<I',data,4)[0]==len(data)-8 and struct.unpack_from('<I',data,16)[0]==16, 'WAV byte count')
    require(struct.unpack_from('<HHIIHH',data,20)==(1,channels,48000,48000*channels*2,channels*2,16), 'WAV format')
    require(struct.unpack_from('<I',data,40)[0]==len(data)-44 and (len(data)-44)%(channels*2)==0, 'WAV data count')
    samples=array.array('h');samples.frombytes(data[44:])
    if sys.byteorder!='little':samples.byteswap()
    return samples,len(samples)//channels

def metadata(source, wanted):
    found=[]
    for block in re.split(r'(?m)^\s*\[\[\s*author_metadata\s*\]\]\s*$',source.decode('utf8'))[1:]:
        block=re.split(r'(?m)^\s*\[',block,maxsplit=1)[0]
        values={}
        for line in block.splitlines():
            match=re.match(r'^\s*(id|optional|value)\s*=\s*(.*?)\s*$',line)
            if match:
                require(match[1] not in values,'duplicate author metadata field')
                raw=match[2]
                values[match[1]]=raw[1:-1] if raw.startswith("'") and raw.endswith("'") else (json_bytes(raw) if raw!='true' else True)
        if values.get('id')==wanted:
            require(values.get('optional') is True and type(values.get('value')) is str,'invalid author metadata')
            found.append(values['value'].encode())
    require(len(found)==1,'missing or repeated source declaration: '+wanted)
    return found[0]


def verify_package(bundle, project):
    files={'manifest.json','project.toml','authored-policy.json','bank.smebank','timing.json','scene-script.json','source-provenance.json','overlay.json','overlay.wav','sidechain.json'}
    require(set(p.name for p in bundle.iterdir())==files,'exact composed authored bundle inventory')
    manifest=json_bytes(read(bundle,'manifest.json'))
    fields(manifest,['schema','profile','project','policy','bank','timing','script','provenance','overlay','audio','sidechain','runtime_qualified'])
    require(manifest['schema']=='bugu.sme.authored-scene-bundle/v1' and manifest['profile']=='bounded_authored_scene_v1' and manifest['runtime_qualified'] is False,'unified bundle identity, no runtime claim')
    names={'project':'project.toml','policy':'authored-policy.json','bank':'bank.smebank','timing':'timing.json','script':'scene-script.json','provenance':'source-provenance.json','overlay':'overlay.json','audio':'overlay.wav','sidechain':'sidechain.json'}
    payload={}
    for key,name in names.items():
        claim=fields(manifest[key],['file','bytes','sha256']);data=read(bundle,name)
        require(claim['file']==name and number(claim['bytes'])==len(data) and sha(claim['sha256'])==digest(data),'payload '+name);payload[key]=data
    require(payload['project']==read(project,'project.toml'),'exact original authored source')
    require(payload['policy']==read(project,'authored-policy.json'),'exact source policy')
    policy=fields(json_bytes(payload['policy']),['schema','max_regions','max_source_frames'])
    require(policy=={'schema':'bugu.sme.authored-scene-policy/v1','max_regions':8,'max_source_frames':384000},'fixed admission limits, not timing curve')
    timing=AuthoredTiming(payload['project']);expected=timing.expectation()
    projection=fields(json_bytes(payload['timing']),['schema','source_sha256','bank_sha256','tempo_id','sample_rate_hz','ppq','meter_numerator','meter_denominator','loop_ticks','loop_frames','regions','cues'])
    require(projection['schema']=='bugu.sme.authored-timing-projection/v1' and projection['source_sha256']==timing.source_sha256 and projection['bank_sha256']==digest(payload['bank']),'projection identities')
    require(projection['tempo_id']==timing.map_id and projection['sample_rate_hz']==48000 and projection['ppq']==960 and projection['meter_numerator']==projection['meter_denominator']==4,'source-derived map and meter')
    require(projection['loop_ticks']==timing.loop_tick and projection['loop_frames']==timing.loop_frames,'independent source loop')
    expected_regions=[{'start_tick':r['start_tick'],'end_tick':r['end_tick'],'milli_bpm':r['milli_bpm'],'start_frame':timing.frame(r['start_tick']),'end_frame':timing.frame(r['end_tick'])} for r in timing.regions]
    require(projection['regions']==expected_regions,'all authored regions, not fixed curve')
    source_cues={q['id']:q for q in timing.source['cues']}
    expected_cues=[{'id':q['id'],'segment_id':stable_id(q['segment']),'kind':q['kind'],'tick':q['tick'],'frame':q['frame'],'tail_frames':q['tail_frames'],'min_lead_frames':source_cues[q['name']].get('min_lead_frames',0)} for q in expected['cues']]
    require(sorted(projection['cues'],key=lambda q:q['id'])==sorted(expected_cues,key=lambda q:q['id']),'all exact source cue identities and mapped frames')
    require(len(timing.source['states'])==4 and len(timing.source['transitions'])==5 and len(timing.source['sounds'])==16 and len(timing.source['layers'])==16,'qualification graph inventory')
    provenance=fields(json_bytes(payload['provenance']),['schema','project_sha256','policy_sha256','sources'])
    require(provenance['schema']=='bugu.sme.authored-source-provenance/v1' and provenance['project_sha256']==digest(payload['project']) and provenance['policy_sha256']==digest(payload['policy']),'source provenance binding')
    sounds={stable_id(s['id']):s for s in timing.source['sounds']};seen=set()
    for item in provenance['sources']:
        fields(item,['sound_id','path','bytes','sha256']);require(item['sound_id'] in sounds and item['sound_id'] not in seen,'one provenance record per actual sound');seen.add(item['sound_id'])
        sound=sounds[item['sound_id']];require(item['path']==sound['source'],'original media path identity')
        data=read(project,item['path']);require(item['bytes']==len(data) and item['sha256']==digest(data)==sound['source_import']['source_hash'],'retained source hash')
        _,frames=wave(data,1);require(frames==timing.loop_frames,'actual media duration equals independent authored map')
    require(len(seen)==16,'all16 independent source WAVs')
    require(metadata(payload['project'],'bugu.stinger-overlay.v1')==payload['overlay'] and metadata(payload['project'],'bugu.fixed-sidechain.v1')==payload['sidechain'],'byte-exact orthogonal composition declarations')
    overlay=fields(json_bytes(payload['overlay']),['schema','stinger_id','source_path','audio_sha256','frames','sync'])
    require(overlay['schema']=='bugu.sme.stinger-overlay-author/v1' and overlay['frames']==48000 and overlay['sync']=='next_beat','reviewed resident overlay')
    require(read(project,overlay['source_path'])==payload['audio'] and overlay['audio_sha256']==digest(payload['audio']),'resident WAV source')
    dsp=fields(json_bytes(payload['sidechain']),['schema','profile','music_gain_db','sidechain_enabled'])
    require(dsp['schema']=='bugu.sme.fixed-sidechain-author/v1' and dsp['profile']=='v3_stinger_fixed_bus_sidechain_v1' and dsp['music_gain_db']==-3 and type(dsp['sidechain_enabled']) is bool,'fixed DSP declaration')
    return {'manifest':manifest,'files':files,'payload':payload,'timing':timing,'expected':expected,'overlay':overlay,'sidechain':dsp}


def load_reference(reference, package, expectation_bytes):
    r=json_bytes(read(reference,'reference.json'))
    require(r['schema']=='bugu.sme.independent-authored-scene-pcm/v1' and r['bank_sha256']==digest(package['payload']['bank']),'independent preDSP bank binding')
    require(r['authored_timing']==package['expected'] and r['independent_expectation_sha256']==digest(expectation_bytes),'source-derived expected facts, not witness')
    require(r['sample_rate']==48000 and r['channels_equal'] is True and r['format']=='f64le' and r['quality_reports_verified']==32,'independent decode/quality')
    rows=r['states'];require(len(rows)==4 and len({s['id'] for s in rows})==4,'allfour source states')
    expected_names={stable_id(s['id']):s['id'] for s in package['timing'].source['states']};pcm={}
    require(set(p.name for p in reference.iterdir())=={'reference.json'}|{s['file'] for s in rows},'reference inventory')
    for state in rows:
        require(expected_names.get(state['id'])==state['name'] and state['track_count']==4,'independent state identity')
        data=read(reference,state['file']);require(state['sha256']==digest(data) and state['bytes']==len(data)==state['frames']*8 and state['frames']==package['timing'].loop_frames,'reference extent')
        values=array.array('d');values.frombytes(data)
        if sys.byteorder!='little':values.byteswap()
        require(all(math.isfinite(v) for v in values),'finite independent PCM');pcm[state['id']]=values
    return pcm
