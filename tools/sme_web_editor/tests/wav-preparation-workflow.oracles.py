#!/usr/bin/env python3
"""Independent WAV conversion plus unchanged project PCM oracle qualification.

python3 wav-preparation-workflow.oracles.py --fixtures FRESH_DIRECTORY
python3 wav-preparation-workflow.oracles.py WORKFLOW_REPORT ORACLE_PIN_JSON
All sample intentions/tolerances are authored before native execution. The SRC
comparison is a low-frequency analytic interior check, not an all-boundary or
bit-exact independent implementation of SBC1. 48 kHz checks ARE byte-exact.
"""
import array
import hashlib
import json
import math
import os
from pathlib import Path
import signal
import stat
import struct
import subprocess
import sys
import zipfile

HERE = Path(__file__).resolve().parent
N = 384000
FROZEN = [
    dict(id='mono48-pcm16', rate=48000, channels=1, bits=16, encoding=1, seconds=10, start=24000, frequency=440, phase=0.13),
    dict(id='stereo44-pcm24', rate=44100, channels=2, bits=24, encoding=1, seconds=12, start=96000, frequency=83, phase=0.37),
    dict(id='stereo96-float32', rate=96000, channels=2, bits=32, encoding=3, seconds=10, start=36000, frequency=107, phase=0.61),
    dict(id='stereo48-float32', rate=48000, channels=2, bits=32, encoding=3, seconds=11, start=60000, frequency=131, phase=0.89),
    dict(id='mono48-float64-ties', rate=48000, channels=1, bits=64, encoding=3, seconds=9, start=12000, frequency=173, phase=1.17),
]

def sha(b): return hashlib.sha256(b).hexdigest()
def load(p): return json.loads(Path(p).read_text())
def put(p, obj): Path(p).write_text(json.dumps(obj, indent=2) + '\n')
def f32(x): return struct.unpack('<f', struct.pack('<f', x))[0]
def waveform(spec, t, channel):
    # Distinct nonzero two-tone analytic source, well below clipping even in a 4-way sum.
    return 0.055 * math.sin(2*math.pi*spec['frequency']*t + spec['phase'] + channel*0.41) + 0.009 * math.sin(2*math.pi*(spec['frequency']+13)*t + channel*0.27)

def expected_sample(spec, frame, ch):
    if spec['id'].endswith('-ties') and frame-spec['start'] in (1000, 1001, 1002, 1003):
        return (0.5, -0.5, 0.5, -0.5)[frame-spec['start']-1000]
    return waveform(spec, frame/spec['rate'], ch)

def header(spec, data_size):
    stride = spec['channels'] * spec['bits']//8
    fmt = struct.pack('<HHIIHH', spec['encoding'], spec['channels'], spec['rate'], spec['rate']*stride, stride, spec['bits'])
    return b'RIFF'+struct.pack('<I', 36+data_size)+b'WAVEfmt '+struct.pack('<I', 16)+fmt+b'data'+struct.pack('<I', data_size)

def fixture_bytes(spec):
    out = bytearray()
    for i in range(spec['rate']*spec['seconds']):
        for ch in range(spec['channels']):
            x = expected_sample(spec, i, ch)
            if spec['encoding'] == 1:
                v = round(x*(1 << (spec['bits']-1)))
                out.extend(v.to_bytes(spec['bits']//8, 'little', signed=True))
            else:
                out.extend(struct.pack('<f' if spec['bits']==32 else '<d', x))
    return header(spec, len(out)) + out

def fixtures(root):
    root.mkdir(mode=0o700)
    result = []
    for spec in FROZEN:
        d = root/spec['id']; d.mkdir()
        raw = fixture_bytes(spec)
        request = dict(schema='bugu.sme.wav-preparation-request/v1', profile='mono48k-eight-second/v1', filename=spec['id']+'.wav', license='Synthetic authored test waveform; declaration unverified; '+spec['id'], original_bytes=len(raw), original_sha256=sha(raw), start_frame_48k=spec['start'], channel_policy='mono_or_stereo_mean/v1', quantization='pcm16_symmetric32767_rne/v1', acknowledged=True)
        req = json.dumps(request, separators=(',', ':')).encode()
        (d/'original.wav').write_bytes(raw); (d/'request.json').write_bytes(req)
        (d/'upload.bin').write_bytes(b'BUGUWAV1'+struct.pack('<I', len(req))+req+raw)
        result.append(dict(spec, original=str(d/'original.wav'), request=str(d/'request.json'), upload=str(d/'upload.bin'), originalSha256=sha(raw), requestSha256=sha(req)))
    intentions = dict(schema='bugu.sme.wav-preparation-workflow-intentions/v1', fixtures=result, canonicalRecipeMapping=[0,1,2,3,4,0,2,3,4,0,1,3,4,0,1,4], exact48k=True, srcInteriorAbsoluteTolerance=4e-5, srcExcludeSelectedBoundaryFrames=1024, generatedBeforeNative=True, waveformDescription='0.055 sin(2pi*f*t+phase+0.41ch) + 0.009 sin(2pi*(f+13)*t+0.27ch); final mono fixture additionally has four explicit +/-0.5 ties', musicalQualityNotImpliedByPreparation=True)
    put(root/'intentions.json', intentions)
    print(json.dumps(dict(fixtures=len(result), intentions=str(root/'intentions.json'))))

def pcm(raw, spec):
    data=raw[44:]; step=spec['bits']//8
    if spec['encoding']==1:
        return [f32(int.from_bytes(data[i:i+step], 'little', signed=True)/(1<<(spec['bits']-1))) for i in range(0,len(data),step)]
    return [f32(x[0]) for x in struct.iter_unpack('<f' if step==4 else '<d',data)]

def check_conversion(spec, downloads):
    raw=Path(spec['original']).read_bytes(); req=Path(spec['request']).read_bytes()
    assert sha(raw)==spec['originalSha256'] and sha(req)==spec['requestSha256']
    assert raw==fixture_bytes(spec), 'Original must equal pre-authored generator, not a conversion-derived fixture'
    assert raw==Path(downloads['original']).read_bytes()
    data=Path(downloads['derived']).read_bytes(); m=load(downloads['manifest'])
    assert len(data)==768044 and data[:44]==header(dict(rate=48000,channels=1,bits=16,encoding=1),768000)
    q=[v[0] for v in struct.iter_unpack('<h',data[44:])]
    decoded=b''.join(struct.pack('<f',v/32768) for v in q)
    assert m['request']==json.loads(req) and m['request_sha256']==sha(req)
    assert m['original']['sha256']==sha(raw) and m['original']['rights_verified'] is False
    for k,v in [('sample_rate_hz',spec['rate']),('channels',spec['channels']),('bits_per_sample',spec['bits']),('frames',spec['seconds']*spec['rate'])]: assert m['original'][k]==v
    assert m['normalized']['frames']==spec['seconds']*48000
    assert m['normalized']['src_algorithm']=='SBC1' and m['normalized']['src_version']==1
    assert m['normalized']['src_algorithm_id']==1396851505
    assert m['normalized']['src_kernel_sha256']=='84d55660f63fef4e2e829ec7e0313af33511ee3a507877e760e526e759640a44'
    assert m['normalized']['src_bypass']==(spec['rate']==48000)
    s=m['selection']; assert s['start_frame']==spec['start'] and s['end_frame']==spec['start']+N
    assert s['excluded_prefix']==dict(start_frame=0,end_frame=spec['start'],frames=spec['start'])
    assert s['excluded_suffix']==dict(start_frame=spec['start']+N,end_frame=spec['seconds']*48000,frames=spec['seconds']*48000-spec['start']-N)
    assert s['channel_operation']==('mono_copy_f32/v1' if spec['channels']==1 else 'stereo_mean_f64_then_f32/v1')
    assert m['prepared']['sha256']==sha(data) and m['prepared']['pcm16le_sha256']==sha(data[44:]) and m['prepared']['decoded_f32le_sha256']==sha(decoded)
    assert m['scope']==dict(lossless=False,original_retained_separately=True,preparation_provenance='separate_package_not_project_portable_zip',musical_quality_gates_passed=False,clipping=False,gain=False,dither=False,padding=False,automatic_silence_trim=False)
    result=dict(id=spec['id'], originalSha256=sha(raw), preparedSha256=sha(data), originalByteExact=True, declarationBound=True, normalizedWindowVerified=True)
    if spec['rate']==48000:
        values=pcm(raw,spec)
        assert m['normalized']['interleaved_f32le_sha256']==sha(b''.join(struct.pack('<f',v) for v in values))
        selected=[]
        for i in range(spec['start'],spec['start']+N):
            x=values[i] if spec['channels']==1 else f32((values[i*2]+values[i*2+1])*0.5)
            selected.append(x)
        assert s['mono_f32le_sha256']==sha(b''.join(struct.pack('<f',v) for v in selected))
        expected=[round(v*32767) for v in selected]
        assert q==expected, 'Independent ties-to-even/crop reference mismatch'
        result.update(exactPcmSamples=N, exactNormalizedAndSelectedHash=True, mismatchedSamples=0, maxAbsoluteError=0)
        if spec['id'].endswith('-ties'):
            assert q[1000:1004]==[16384,-16384,16384,-16384]
            result['explicitHalfTieCases']=4
    else:
        # Compare ideal pre-authored continuous source at native target time.
        # Quantizer decodes /32768, so include its explicit 32767/32768 factor.
        errors=[]
        for i in range(1024,N-1024):
            t=(spec['start']+i)/48000
            expected=sum(waveform(spec,t,ch) for ch in range(spec['channels']))/spec['channels'] * 32767/32768
            errors.append(abs(q[i]/32768-expected))
        maximum=max(errors); assert maximum<=4e-5, maximum
        result.update(analyticSrcInteriorSamples=len(errors), maxAbsoluteError=maximum, rmsError=math.sqrt(sum(x*x for x in errors)/len(errors)), absoluteTolerance=4e-5, excludedSelectedBoundaryFrames=2048, allBoundaryClaimed=False, independentSbc1BitExactClaimed=False)
    return result

def check_package(record, spec):
    paths=record['downloads']; root=Path(record['operationRoot'])
    disk=load(root/'preparation-receipt.json')
    exact={'inputs/request.json':Path(spec['request']).read_bytes(),'inputs/original.wav':Path(spec['original']).read_bytes(),'prepared/prepared.wav':Path(paths['derived']).read_bytes(),'prepared/manifest.json':Path(paths['manifest']).read_bytes()}
    with zipfile.ZipFile(paths['package']) as z:
        assert z.testzip() is None
        assert set(z.namelist())==set(exact)|{'receipt.json','README.txt'} and len(z.infolist())==6
        for info in z.infolist():
            assert info.compress_type==zipfile.ZIP_STORED and not info.flag_bits&1 and not stat.S_ISLNK(info.external_attr>>16)
        for name, raw in exact.items(): assert z.read(name)==raw
        receipt=json.loads(z.read('receipt.json'))
        assert receipt=={k:v for k,v in disk.items() if k not in ('packageReceiptSha256','packageSha256','packageBytes')}
        assert sha(z.read('receipt.json'))==disk['packageReceiptSha256']
        assert b'not a portable project' in z.read('README.txt')
    for key, file in [('requestSha256',spec['request']),('originalSha256',spec['original']),('preparedSha256',paths['derived']),('manifestSha256',paths['manifest']),('packageSha256',paths['package']),('prepareResultSha256',root/'prepare-result.json'),('verifyResultSha256',root/'verify-result.json'),('intentSha256',root/'preparation-intent.json')]: assert disk[key]==sha(Path(file).read_bytes())
    assert disk['toolSha256']==record['toolSha256']
    return dict(id=spec['id'],completeSixFileInventoryAndCrc=True, nativeAndWrapperBindingsVerified=True, originalBytesExact=True, packageSha256=sha(Path(paths['package']).read_bytes()))

def invoke(args, logfile):
    with logfile.open('x') as log:
        p=subprocess.Popen(args,stdout=log,stderr=subprocess.STDOUT,start_new_session=True)
        code=p.wait(timeout=7200)
    assert code==0, (args,code,logfile)
    for pid in (p.pid,-p.pid):
        try: os.kill(pid,0)
        except ProcessLookupError: pass
        else: raise AssertionError('Oracle runner process/group survived')
    return dict(pid=p.pid, exitCode=code, pidAndGroupAbsent=True)

def verify(report_path,pin_path):
    r=load(report_path); assert r['status']=='passed'
    root=report_path.parent; out=root/'independent-preparation-oracles'; out.mkdir(mode=0o700)
    intention=load(r['intentions']); freeze=load(root/'source-freeze.json')
    assert sha(Path(r['intentions']).read_bytes())==freeze['intentionsSha256']==r['intentionsSha256']
    assert freeze['createdBeforeAnyServer'] and freeze['oracleHarnessSha256']==sha(Path(__file__).read_bytes())
    for tool in freeze['pins'].values(): assert sha(Path(tool['path']).read_bytes())==tool['sha256']
    conversions=[]; packages=[]
    try:
        for spec,record in zip(intention['fixtures'],r['preparations']):
            assert spec['id']==record['fixtureId']
            conversions.append(check_conversion(spec,record['downloads']))
            packages.append(check_package(record,spec))
            for key in ('original','derived','manifest','package'): assert Path(record['downloads'][key]).read_bytes()==Path(record['restoredDownloads'][key]).read_bytes()
            put(out/'progress.json',dict(conversions=conversions,packages=packages))
        recipe=load(r['recipe']); stems=[s for scene in recipe['scenes'] for s in scene['stems']]
        assert len(stems)==16
        for i,s in enumerate(stems):
            canonical=Path(r['recipe']).parent/s['path']; record=r['preparations'][intention['canonicalRecipeMapping'][i]]
            assert canonical.read_bytes()==Path(record['restoredDownloads']['derived']).read_bytes()
            assert canonical.stat().st_nlink==1
            assert s['license'].startswith('Explicit selected canonical derivative; separate preparation package retained; ')
        old=load(r['stemReport']); assert old['status']=='passed'
        for profile in old['profiles']:
            for key in ('createdProject','exportSource','importedProject'):
                d=Path(profile[key]); names=[p.relative_to(d).as_posix() for p in d.rglob('*')]
                assert not any('preparation' in name for name in names)
                for s in load(root/'stem-workflow/test-intentions.json')['selections'][0 if profile['label']=='ordinary' else 1]['sources']:
                    assert s['sha256'] in {c['preparedSha256'] for c in conversions}
                    assert s['sha256'] not in {c['originalSha256'] for c in conversions}
                for name in ('source-provenance.json','source-provenance-v3.json'):
                    text=(d/name).read_text(); assert 'wav-preparation-manifest' not in text and 'original_retained_separately' not in text
        custody=invoke([sys.executable,str(HERE/'stem-reuse-v3.oracles.py'),r['stemReport'],str(pin_path)],out/'stem-oracles.log')
        old_oracle=load(root/'stem-workflow/independent-oracles/summary.json')
        result=dict(status='passed', conversions=conversions, preparationPackages=packages, retainedOriginalCount=5, canonicalPreparedCount=5, exact48kPcmSamples=sum(x.get('exactPcmSamples',0) for x in conversions), analyticSrcInteriorSamples=sum(x.get('analyticSrcInteriorSamples',0) for x in conversions), projectOriginalsAreCanonicalPreparedFilesNotTruePreConversionOriginals=True, projectDoesNotClaimPreparationAncestry=True, ordinaryCanonicalOriginalCount=1, cueCanonicalOriginalCount=4, nativeSoundCountPerProfile=16, builds=len(old['builds']), projectGuards=len(old['guards']), projectNativeLaunches=old['nativeSpawns'], independentRuntimePcmChecks=old_oracle['independentPcmChecks'], independentRuntimeOracleNegatives=len(old_oracle['negativeChecks']), independentRealSumChecks=len(old_oracle['sameOriginalSummationChecks']), portableProjectInventories=len(old_oracle['archives']), runtimeOracleCustody=custody, runtimeOracleSummary=str(root/'stem-workflow/independent-oracles/summary.json'), allBoundaryPcmClaimed=False,browserExecution=False,deviceAudioOrListeningClaimed=False)
        put(out/'summary.json',result); put(root/'qualified-report.json',dict(r,independentConversionAndPcmVerified=True,independentSummary=str(out/'summary.json')))
        print(json.dumps(result))
    except BaseException as error:
        put(out/'failure.json',dict(error=repr(error), conversions=conversions, packages=packages)); raise

if __name__=='__main__':
    assert len(sys.argv)==3,__doc__
    if sys.argv[1]=='--fixtures': fixtures(Path(sys.argv[2]).resolve())
    else: verify(Path(sys.argv[1]).resolve(),Path(sys.argv[2]).resolve())
