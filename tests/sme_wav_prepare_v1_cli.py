#!/usr/bin/env python3
"""Independent bounded native WAV preparation regression; retains every invocation/fixture.

Usage: python3 tests/sme_wav_prepare_v1_cli.py --binary PATH --evidence DIR
Silence matrix proves supported representations and SRC frame accounting, not musical quality.
"""
import argparse, array, hashlib, json, math, os, struct, subprocess, sys, time
from pathlib import Path

SCHEMA='bugu.sme.wav-preparation-request/v1'
N=384000
TEMPO_SCHEMA='bugu.sme.wav-preparation-request/constant-tempo-v1'
TEMPO_PROFILE='mono48k-four-bar-constant-tempo/v1'

def tempo_request(original,bpm,**kw):
    return request(original,schema=TEMPO_SCHEMA,profile=TEMPO_PROFILE,bpm=bpm,**kw)

def sha(b): return hashlib.sha256(b).hexdigest()
def chunk(k,b): return k+struct.pack('<I',len(b))+b+(b'\0' if len(b)&1 else b'')
def riff(chunks):
    b=b'WAVE'+b''.join(chunks)
    return b'RIFF'+struct.pack('<I',len(b))+b

def wav(rate=48000, channels=1, kind='pcm16', seconds=8, frames=None, samples=None, extra=(), fact=False, extensible=False, mask=None):
    bits=int(kind[3:] if kind.startswith('pcm') else kind[5:]); floating=kind.startswith('float'); tag=3 if floating else 1
    frames=rate*seconds if frames is None else frames
    align=channels*bits//8
    fmt=struct.pack('<HHIIHH',0xfffe if extensible else tag,channels,rate,rate*align,align,bits)
    if extensible:
        fmt+=struct.pack('<HHI',22,bits,(4 if channels==1 else 3) if mask is None else mask)+struct.pack('<IHH8s',tag,0,0x10,b'\x80\0\0\xaa\0\x38\x9b\x71')
    if samples is None: data=(b'\x80' if kind=='pcm8' else b'\0')*(frames*align)
    else:
        def encode(v):
            if floating: return struct.pack('<f' if bits==32 else '<d',v)
            if bits==8: return bytes([round(v*128)+128])
            return round(v*(1<<(bits-1))).to_bytes(bits//8,'little',signed=True)
        pattern=b''.join(encode(v) for v in samples)
        data=(pattern*((frames*align+len(pattern)-1)//len(pattern)))[:frames*align]
    return riff([chunk(b'fmt ',fmt)]+([chunk(b'fact',struct.pack('<I',frames))] if fact else [])+list(extra)+[chunk(b'data',data)])

def request(original, **kw):
    r=dict(schema=SCHEMA,profile='mono48k-eight-second/v1',filename='source.wav',license='Independent synthetic test fixture',original_bytes=len(original),original_sha256=sha(original),start_frame_48k=0,channel_policy='mono_or_stereo_mean/v1',quantization='pcm16_symmetric32767_rne/v1',acknowledged=True)
    r.update(kw); return json.dumps(r,separators=(',',':'),ensure_ascii=False).encode()

def canonical(payload):
    return riff([chunk(b'fmt ',struct.pack('<HHIIHH',1,1,48000,96000,2,16)),chunk(b'data',payload)])

def inventory(root):
    result={}
    for p in sorted(root.rglob('*')):
        st=p.lstat(); key=str(p.relative_to(root))
        if p.is_symlink(): result[key]=('link',os.readlink(p))
        elif p.is_file(): result[key]=('file',sha(p.read_bytes()),st.st_mtime_ns,st.st_mode)
        elif p.is_dir(): result[key]=('dir',st.st_mode)
        else: result[key]=('special',st.st_mode)
    return result

class Suite:
    def __init__(self,binary,root): self.binary=binary; self.root=root; self.results=[]; self.count=0
    def call(self,name,args,ok,tempo=False):
        self.count+=1; log=self.root/'logs'/f'{self.count:04d}-{name}.json'; start=time.monotonic()
        try:
            p=subprocess.run([self.binary]+list(map(str,args)),capture_output=True,timeout=180)
            log.with_suffix('.stdout').write_bytes(p.stdout); log.with_suffix('.stderr').write_bytes(p.stderr)
            record=dict(command=[self.binary]+list(map(str,args)),returncode=p.returncode,stdout=p.stdout.decode(errors='replace'),stderr=p.stderr.decode(errors='replace'),seconds=time.monotonic()-start)
            passed=(p.returncode==0)==ok
        except subprocess.TimeoutExpired as e:
            record=dict(command=[self.binary]+list(map(str,args)),timeout=True,seconds=time.monotonic()-start); passed=False
        record['expected_success']=ok; record['passed']=passed; log.write_text(json.dumps(record,indent=2)); self.results.append((name,passed))
        if passed:
            try:
                obj=json.loads(record['stdout'] if ok else record['stderr'])
                assert obj['schema']==(('bugu.sme.wav-preparation-result/constant-tempo-v1' if tempo else 'bugu.sme.wav-preparation-result/v1') if ok else 'bugu.sme.wav-preparation-error/v1')
                assert (obj.get('verified') is True and obj['action']==str(args[0])) if ok else (not record['stdout'] and isinstance(obj['code'],str))
            except (ValueError,KeyError,AssertionError):
                raise AssertionError(f'{name}: invalid result/error envelope; see {log}')
        if not passed: raise AssertionError(f'{name}: unexpected CLI result; see {log}')
        return obj
    def fixture(self,name,data=None,req=None):
        base=self.root/'cases'/name; base.mkdir(parents=True); inputs=base/'inputs'; inputs.mkdir()
        data=wav() if data is None else data
        (inputs/'original.wav').write_bytes(data); (inputs/'request.json').write_bytes(request(data) if req is None else req)
        return base,inputs,base/'prepared'
    def good(self,name,data=None,req=None,payload=None,repeat=False):
        base,i,o=self.fixture(name,data,req); before=inventory(i)
        requested=json.loads((i/'request.json').read_bytes())
        tempo=requested['schema']==TEMPO_SCHEMA
        # Independent four bars * four quarter notes * seconds/minute * rate.
        n=(4*4*60*48000)//requested['bpm'] if tempo else N
        result_schema='bugu.sme.wav-preparation-result/constant-tempo-v1' if tempo else 'bugu.sme.wav-preparation-result/v1'
        result=self.call(name,['prepare',i/'request.json','--into',o],True,tempo=tempo)
        assert inventory(i)==before,'prepare changed inputs'
        assert set(p.name for p in o.iterdir())=={'prepared.wav','manifest.json'}
        out=(o/'prepared.wav').read_bytes(); manifest=(o/'manifest.json').read_bytes()
        assert len(out)==44+n*2 and len(manifest)<=16384
        assert out[:44]==canonical(b'\0'*(n*2))[:44]
        if payload is not None: assert out==canonical(payload),name+': PCM mismatch'
        m=json.loads(manifest); assert isinstance(m,dict)
        assert list(m)==['schema','profile','request_sha256','request_bytes','request','original','normalized','selection','prepared','scope']
        assert m['schema']==('bugu.sme.wav-preparation-manifest/constant-tempo-v1' if tempo else 'bugu.sme.wav-preparation-manifest/v1')
        assert m['profile']==requested['profile']
        assert ('bpm' in m['request'])==tempo
        assert m['request']==json.loads((i/'request.json').read_bytes())
        r=m['request']; start=r['start_frame_48k']; norm=m['normalized']; sel=m['selection']; prep=m['prepared']
        assert m['request_bytes']==len((i/'request.json').read_bytes())
        assert m['original']['rights_verified'] is False
        assert sel['start_frame']==start and sel['end_frame']==start+n and sel['frames']==n
        assert sel['excluded_prefix']==dict(start_frame=0,end_frame=start,frames=start)
        assert sel['excluded_suffix']==dict(start_frame=start+n,end_frame=norm['frames'],frames=norm['frames']-start-n)
        assert norm['src_algorithm']=='SBC1' and norm['src_algorithm_id']==0x53424331 and norm['src_version']==1
        assert norm['samples']==norm['frames']*norm['channels']
        assert prep['bytes']==44+n*2 and prep['frames']==n and prep['pcm16le_bytes']==n*2
        assert prep['decoded_f32le_sha256']==sha(b''.join(struct.pack('<f',v[0]/32768) for v in struct.iter_unpack('<h',out[44:])))
        assert m['scope']==dict(lossless=False,original_retained_separately=True,preparation_provenance='separate_package_not_project_portable_zip',musical_quality_gates_passed=False,clipping=False,gain=False,dither=False,padding=False,automatic_silence_trim=False)
        source=(i/'original.wav').read_bytes(); pos=12; fmt=None; raw=None
        while pos<len(source):
            tag=source[pos:pos+4]; size=struct.unpack_from('<I',source,pos+4)[0]; content=source[pos+8:pos+8+size]
            if tag==b'fmt ': fmt=content
            if tag==b'data': raw=content
            pos+=8+size+(size&1)
        encoding,ch,rate,_,align,bits=struct.unpack_from('<HHIIHH',fmt)
        if encoding==0xfffe: encoding=struct.unpack_from('<I',fmt,24)[0]
        assert m['original']['frames']==len(raw)//align and m['original']['sample_rate_hz']==rate and m['original']['channels']==ch
        assert norm['src_bypass']==(rate==48000)
        assert norm['frames']==(len(raw)//align)*48000//rate
        assert sel['channel_operation']==('mono_copy_f32/v1' if ch==1 else 'stereo_mean_f64_then_f32/v1')
        if rate==48000:
            if encoding==3: vals=[v[0] for v in struct.iter_unpack('<f' if bits==32 else '<d',raw)]
            elif bits==8: vals=[(v-128)/128 for v in raw]
            else: vals=[int.from_bytes(raw[j:j+bits//8],'little',signed=True)/(1<<(bits-1)) for j in range(0,len(raw),bits//8)]
            f32=b''.join(struct.pack('<f',v) for v in vals)
            assert norm['interleaved_f32le_sha256']==sha(f32)
            vals=[v[0] for v in struct.iter_unpack('<f',f32)]
            mono=vals[start:start+n] if ch==1 else [(vals[j]+vals[j+1])*0.5 for j in range(start*2,(start+n)*2,2)]
            assert sel['mono_f32le_sha256']==sha(b''.join(struct.pack('<f',v) for v in mono))
        elif payload==b'\0'*(n*2):
            assert norm['interleaved_f32le_sha256']==sha(b'\0'*(norm['samples']*4))
            assert sel['mono_f32le_sha256']==sha(b'\0'*(n*4))
        text=manifest.decode(); original=(i/'original.wav').read_bytes(); reqbytes=(i/'request.json').read_bytes()
        for digest in [sha(out),sha(original),sha(reqbytes),sha(out[44:])]: assert digest in text,name+': missing hash '+digest
        expected=dict(schema=result_schema,action='prepare',verified=True,request_sha256=sha(reqbytes),original_sha256=sha(original),prepared_sha256=sha(out),manifest_sha256=sha(manifest),request_bytes=len(reqbytes),original_bytes=len(original),prepared_bytes=len(out),manifest_bytes=len(manifest),prepared_frames=n)
        assert result==expected,name+': stdout result does not bind retained files'
        before_all=inventory(base); verified=self.call(name+'-verify',['verify',i/'request.json','--prepared',o],True,tempo=tempo); assert inventory(base)==before_all,'verify wrote files'
        expected['action']='verify'; assert verified==expected,name+': verify result mismatch'
        if repeat:
            o2=base/'repeat'; self.call(name+'-repeat',['prepare',i/'request.json','--into',o2],True,tempo=tempo)
            assert (o2/'prepared.wav').read_bytes()==out and (o2/'manifest.json').read_bytes()==manifest
        return base,i,o
    def bad(self,name,data=None,req=None,mutate=None):
        base,i,o=self.fixture(name,data,req)
        if mutate: mutate(base,i,o)
        before=inventory(i); self.call(name,['prepare',i/'request.json','--into',o],False); assert inventory(i)==before,'failure changed inputs'
    def run_tempo(self):
        pattern=[0,0.5,-0.5,0.25,-0.25]
        data=wav(kind='float32',samples=pattern)
        for bpm in [120,125,128,144,150]:
            n=4*4*60*48000//bpm
            # Exercise the exact end of an eight-second source, plus one frame.
            start=N-n
            payload=b''.join(struct.pack('<h',round(pattern[(start+j)%len(pattern)]*32767)) for j in range(n))
            b,i,o=self.good(f'tempo-{bpm}-last-window',data,tempo_request(data,bpm,start_frame_48k=start),payload=payload,repeat=True)
            self.bad(f'tempo-{bpm}-overrun',data,tempo_request(data,bpm,start_frame_48k=start+1))
            # Same frame selection at 120 BPM must be byte-identical to legacy WAV.
            if bpm==120:
                _,_,old=self.good('tempo-legacy-identical-wav',data,request(data),payload=payload)
                assert (old/'prepared.wav').read_bytes()==(o/'prepared.wav').read_bytes()
                assert b'"bpm"' not in (old/'manifest.json').read_bytes()
            manifest=o/'manifest.json'; raw=manifest.read_bytes()
            (b/'retained-manifest.json').write_bytes(raw)
            m=json.loads(raw); m['request']['bpm']=150 if bpm!=150 else 128
            manifest.write_text(json.dumps(m,separators=(',',':')))
            before=inventory(b)
            result=self.call(f'tempo-{bpm}-manifest-tamper',['verify',i/'request.json','--prepared',o],False)
            assert result['code']=='ManifestMismatch' and inventory(b)==before
        # Both SRC paths and stereo downmix retain dynamic lengths and full-source hashes.
        for rate in [44100,96000]:
            d=wav(rate=rate,channels=2)
            self.good(f'tempo-src-{rate}',d,tempo_request(d,128),payload=b'\0'*(360000*2))
        d=wav(seconds=16)
        self.good('tempo-start-upper-bound',d,tempo_request(d,150,start_frame_48k=N),payload=b'\0'*(307200*2))
        for bpm in [None,True,'128',128.0,128.5,119,121,151,-1,4294967296]:
            self.bad('tempo-invalid-bpm-'+str(bpm),data,tempo_request(data,bpm))
        valid=json.loads(tempo_request(data,128))
        missing=dict(valid); del missing['bpm']
        self.bad('tempo-missing-bpm',data,json.dumps(missing).encode())
        self.bad('tempo-unknown-field',data,tempo_request(data,128,unknown=1))
        self.bad('tempo-start-above-bound',data,tempo_request(data,150,start_frame_48k=N+1))
        self.bad('legacy-extra-bpm',data,request(data,bpm=120))
        self.bad('legacy-null-bpm',data,request(data,bpm=None))
        self.bad('legacy-new-profile',data,request(data,profile=TEMPO_PROFILE))
        self.bad('tempo-old-profile',data,request(data,schema=TEMPO_SCHEMA,bpm=128))
        self.bad('legacy-schema-new-profile-bpm',data,request(data,profile=TEMPO_PROFILE,bpm=128))
        rb=tempo_request(data,128)
        self.bad('tempo-duplicate-bpm',data,rb[:-1]+b',"bpm":128}')
        self.bad('tempo-exponent-bpm',data,rb.replace(b'"bpm":128',b'"bpm":1.28e2'))
        # Shorter selection does not relax the original duration or source validation.
        d=wav(frames=307200)
        self.bad('tempo-short-original',d,tempo_request(d,150))
        d=bytearray(wav(kind='float32')); struct.pack_into('<f',d,len(d)-4,float('nan')); d=bytes(d)
        self.bad('tempo-invalid-sample-outside-window',d,tempo_request(d,150))
        # Semantically equal JSON must not substitute for retained request bytes.
        b,i,o=self.good('tempo-request-byte-binding',data,tempo_request(data,128))
        p=i/'request.json'; raw=p.read_bytes(); (b/'retained-request.json').write_bytes(raw)
        p.write_bytes(raw+b'\n'); before=inventory(b)
        result=self.call('tempo-request-byte-tamper',['verify',p,'--prepared',o],False)
        assert result['code']=='ManifestMismatch' and inventory(b)==before

    def run(self):
        self.run_tempo()
        zero=b'\0'*(N*2)
        for kind in ['pcm8','pcm16','pcm24','pcm32','float32','float64']:
            for rate in [44100,48000,96000]:
                for channels in [1,2]: self.good(f'matrix-{kind}-{rate}-{channels}',wav(rate,channels,kind),payload=zero)
        # Analytic low-frequency reference is independent of the native SRC implementation.
        # Compare interior PCM against an ideal target-rate signal with explicit bounded tolerance.
        for rate in [44100,96000]:
            for channels in [1,2]:
                name=f'analytic-src-{rate}-{channels}'; start=12345
                def signal(t,channel=0): return 0.2*math.sin(2*math.pi*73*t) if channel==0 else 0.1*math.cos(2*math.pi*127*t)
                values=array.array('f',(signal(frame/rate,c) for frame in range(rate*9) for c in range(channels)))
                if sys.byteorder!='little': values.byteswap()
                data=riff([chunk(b'fmt ',struct.pack('<HHIIHH',3,channels,rate,rate*channels*4,channels*4,32)),chunk(b'data',values.tobytes())])
                b,i,o=self.good(name,data,request(data,start_frame_48k=start))
                pcm=[x[0] for x in struct.iter_unpack('<h',(o/'prepared.wav').read_bytes()[44:])]
                errors=[]
                for j in range(1024,N-1024):
                    t=(start+j)/48000
                    ideal=signal(t) if channels==1 else (signal(t)+signal(t,1))*0.5
                    errors.append(pcm[j]-round(ideal*32767))
                maximum=max(map(abs,errors)); rms=math.sqrt(sum(e*e for e in errors)/len(errors))
                metrics=dict(source_rate_hz=rate,channels=channels,start_frame_48k=start,comparison='analytic sine 73Hz and stereo cosine 127Hz; ideal target48k quantized ties-even',excluded_output_edge_frames=1024,compared_frames=len(errors),max_error_pcm16_lsb=maximum,rms_error_pcm16_lsb=rms,max_allowed_lsb=8,rms_allowed_lsb=2,limitation='Bounded low-frequency correctness check only; not general SRC equivalence or musical quality.')
                (b/'analytic-metrics.json').write_text(json.dumps(metrics,indent=2))
                assert maximum<=8 and rms<=2,name+': analytic SRC tolerance exceeded'
        pattern=[0,0.5,-0.5,0.25,-0.25]; start=12347
        data=wav(seconds=9,kind='float32',samples=pattern)
        payload=b''.join(struct.pack('<h',round(pattern[(start+j)%len(pattern)]*32767)) for j in range(N))
        self.good('patterned48k-nonzero-crop',data,request(data,start_frame_48k=start),payload=payload,repeat=True)
        for v,q in [(0.5,16384),(-0.5,-16384),(1,32767),(-1,-32767)]:
            self.good('rne-'+str(v),wav(kind='float32',samples=[v]),payload=struct.pack('<h',q)*N,repeat=True)
        self.good('opposite-phase',wav(channels=2,kind='float64',samples=[0.5,-0.5]),payload=zero)
        self.good('stereo-mean',wav(channels=2,kind='float64',samples=[0.5,0]),payload=struct.pack('<h',8192)*N)
        for channels in [1,2]: self.good('extensible-'+str(channels),wav(channels=channels,extensible=True),payload=zero)
        self.good('valid-fact',wav(fact=True),payload=zero)
        data=wav(); self.good('minimal-wav-basename',data,request(data,filename='.wav'),payload=zero)
        data=bytearray(wav(kind='pcm8',frames=N+1)); data[-1]=0x7f; data=bytes(data)
        self.good('nonzero-riff-pad',data,request(data,start_frame_48k=1),payload=zero)
        self.good('encoded-cap-below',wav(rate=96000,channels=2,kind='float64',seconds=10),payload=zero)
        self.bad('encoded-cap-above-valid-wave',wav(rate=96000,channels=2,kind='float64',seconds=11))
        for rate in [44100,48000,96000]:
            d=wav(rate=rate,seconds=16); self.good(f'last-window-{rate}',d,request(d,start_frame_48k=N),payload=zero)
            self.bad(f'short-{rate}',wav(rate=rate,frames=rate*8-1))
            self.bad(f'long-{rate}',wav(rate=rate,frames=rate*16+1))
        d=wav(seconds=9); self.good('unaligned-window',d,request(d,start_frame_48k=123),payload=zero)
        self.bad('window-overrun',req=request(wav(),start_frame_48k=1))
        # Discontinuity after the selected window must still reject SRC overshoot.
        d=bytearray(wav(rate=44100,kind='float32',seconds=9))
        d[44+44100*8*4:]=struct.pack('<f',-1)*22050+struct.pack('<f',1)*22050
        self.bad('src-overshoot-outside-window',bytes(d))
        for kind,v,label in [('float32',float('nan'),'nan'),('float64',float('inf'),'inf'),('float32',1.01,'range'),('float64',1.0000000000000002,'f64-near-one')]:
            d=bytearray(wav(seconds=9,kind=kind)); struct.pack_into('<f' if kind=='float32' else '<d',d,len(d)-(4 if kind=='float32' else 8),v); self.bad('outside-crop-'+label,bytes(d))
        for key,value in [('acknowledged',False),('start_frame_48k',-1),('start_frame_48k',N+1),('start_frame_48k',0.5),('original_bytes',1),('original_sha256','A'*64),('filename','../x.wav'),('filename','x.mp3'),('filename','x\n.wav'),('license',' '),('license',' x '),('schema','other'),('unknown',1)]:
            self.bad('request-'+key+'-'+str(value).replace('/','_').replace('\n','_'),req=request(wav(),**{key:value}))
        for name,changes in [('license-feff-prefix',dict(license='\ufeffdeclaration')),('license-feff-suffix',dict(license='declaration\ufeff')),('license-c1',dict(license='declaration\u0085x')),('filename-c1',dict(filename='a\u0085.wav'))]:
            self.bad(name,req=request(wav(),**changes))
        rb=request(wav())
        self.bad('filename-unpaired-surrogate',req=rb.replace(b'source.wav',b'bad'+bytes([92])+b'ud800.wav'))
        self.bad('license-unpaired-surrogate',req=rb.replace(b'Independent synthetic test fixture',b'bad'+bytes([92])+b'udfff'))
        rb=request(wav()); self.bad('duplicate-request-key',req=rb[:-1]+b',"schema":"'+SCHEMA.encode()+b'"}')
        self.bad('request-too-large',req=rb+b' '*16385)
        for tag in [b'LIST',b'JUNK',b'bext',b'cue ']: self.bad('unknown-'+tag.decode().strip(),wav(extra=[chunk(tag,b'1234')]))
        self.bad('bad-fact-length',wav(extra=[chunk(b'fact',b'12')]))
        self.bad('bad-fact-frames',wav(extra=[chunk(b'fact',struct.pack('<I',1))]))
        self.bad('duplicate-fact',wav(fact=True,extra=[chunk(b'fact',struct.pack('<I',N))]))
        self.bad('wrong-channel-mask',wav(extensible=True,mask=3))
        self.bad('rate-unsupported',wav(rate=32000))
        self.bad('channels-unsupported',wav(channels=3))
        self.bad('source-over-cap',b'RIFF'+b'\0'*(16777217-4))
        self.bad('input-extra',mutate=lambda b,i,o:(i/'extra').write_text('x'))
        self.bad('existing-destination',mutate=lambda b,i,o:o.mkdir())
        self.bad('output-equals-inputs',mutate=lambda b,i,o:o.symlink_to(i,target_is_directory=True))
        self.bad('output-symlink',mutate=lambda b,i,o:o.symlink_to(b/'elsewhere',target_is_directory=True))
        for file in ['original.wav','request.json']:
            def link(b,i,o,file=file):
                p=i/file; target=b/('retained-'+file); p.rename(target); p.symlink_to(target)
            self.bad('symlink-'+file,mutate=link)
            def hard(b,i,o,file=file): os.link(i/file,b/('alias-'+file))
            self.bad('hardlink-'+file,mutate=hard)
            def fifo(b,i,o,file=file):
                p=i/file; p.rename(b/('retained-'+file)); os.mkfifo(p)
            self.bad('fifo-'+file,mutate=fifo)
        b,i,o=self.fixture('intermediate-symlink'); real=b/'real-inputs'; i.rename(real); i.symlink_to(real,target_is_directory=True)
        self.call('intermediate-symlink',['prepare',i/'request.json','--into',o],False)
        b,i,o=self.fixture('output-within-input'); self.call('output-within-input',['prepare',i/'request.json','--into',i/'nested'],False)
        for name,target in [('prepared','prepared.wav'),('manifest','manifest.json'),('request','request.json'),('original','original.wav')]:
            b,i,o=self.good('tamper-'+name,payload=zero)
            p=(i if name in ['request','original'] else o)/target; raw=p.read_bytes(); (b/('retained-'+target)).write_bytes(raw)
            p.write_bytes(raw[:-1]+bytes([raw[-1]^1])); before=inventory(b)
            self.call('tampered-'+name,['verify',i/'request.json','--prepared',o],False); assert inventory(b)==before
        for target in ['prepared.wav','manifest.json']:
            for mode in ['symlink','hardlink','fifo']:
                b,i,o=self.good('verify-'+mode+'-'+target,payload=zero)
                p=o/target; retained=b/('retained-'+target)
                if mode=='hardlink': os.link(p,retained)
                else:
                    p.rename(retained)
                    if mode=='symlink': p.symlink_to(retained)
                    else: os.mkfifo(p)
                before=inventory(b); self.call('verify-'+mode+'-'+target,['verify',i/'request.json','--prepared',o],False); assert inventory(b)==before
        b,i,o=self.good('verify-output-extra',payload=zero); (o/'extra').write_text('x')
        self.call('verify-output-extra',['verify',i/'request.json','--prepared',o],False)


def main():
    ap=argparse.ArgumentParser(); ap.add_argument('--binary',required=True); ap.add_argument('--evidence',required=True); ap.add_argument('--tempo-only',action='store_true'); a=ap.parse_args()
    root=Path(a.evidence).resolve(); root.mkdir(parents=True,exist_ok=False); (root/'logs').mkdir(); (root/'cases').mkdir()
    binary=Path(a.binary).resolve()
    environment=dict(binary=str(binary),binary_sha256=sha(binary.read_bytes()),harness_sha256=sha(Path(__file__).read_bytes()),python=sys.version)
    (root/'execution-environment.json').write_text(json.dumps(environment,indent=2))
    s=Suite(str(binary),root)
    try:
        if a.tempo_only: s.run_tempo()
        else: s.run()
    finally:
        (root/'summary.json').write_text(json.dumps(dict(invocations=s.count,results=s.results,binary_sha256_end=sha(binary.read_bytes()),binary_hash_unchanged=(environment['binary_sha256']==sha(binary.read_bytes())),limitations=['Synthetic native conversion checks do not establish musical quality.']),indent=2))
    print(f'PASS {s.count} native CLI invocations; evidence: {root}')
if __name__=='__main__': main()
