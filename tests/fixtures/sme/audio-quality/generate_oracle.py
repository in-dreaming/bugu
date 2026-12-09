#!/usr/bin/env python3
"""Original MIT reference/analytic fixtures, independent of production Zig.
No production modules or generated reports are read. Python stdlib only.
True peak uses scatter convolution on the 192kHz grid. LUFS uses full arrays,
DF-I recurrence, direct window summation; production uses DF-II and 100ms bins.
"""
import cmath
import hashlib
import json
import math
from pathlib import Path
import struct

ROOT = Path(__file__).resolve().parent
FS = 48000
# Numerical specifications from BS.1770-5 Annex 2, rows are input-delay taps.
FIR = [
 [0.0017089843750,-0.0291748046875,-0.0189208984375,-0.0083007812500],
 [0.0109863281250,0.0292968750000,0.0330810546875,0.0148925781250],
 [-0.0196533203125,-0.0517578125000,-0.0582275390625,-0.0266113281250],
 [0.0332031250000,0.0891113281250,0.1015625000000,0.0476074218750],
 [-0.0594482421875,-0.1665039062500,-0.2003173828125,-0.1022949218750],
 [0.1373291015625,0.4650878906250,0.7797851562500,0.9721679687500],
 [0.9721679687500,0.7797851562500,0.4650878906250,0.1373291015625],
 [-0.1022949218750,-0.2003173828125,-0.1665039062500,-0.0594482421875],
 [0.0476074218750,0.1015625000000,0.0891113281250,0.0332031250000],
 [-0.0266113281250,-0.0582275390625,-0.0517578125000,-0.0196533203125],
 [0.0148925781250,0.0330810546875,0.0292968750000,0.0109863281250],
 [-0.0083007812500,-0.0189208984375,-0.0291748046875,0.0017089843750],
]
B = [[1.53512485958697,-2.69169618940638,1.19839281085285],[1.,-2.,1.]]
A = [[1.,-1.69065929318241,0.73248077421585],[1.,-1.99004745483398,0.99007225036621]]

def filt(xs, b, a):
    ys = [0.] * len(xs)
    for i,x in enumerate(xs):
        y = b[0]*x
        for j in (1,2):
            if i >= j:
                y += b[j]*xs[i-j] - a[j]*ys[i-j]
        ys[i] = y
    return ys

def reference(chans,weights):
    n = len(chans[0])
    peaks = []
    for xs in chans:
        out = [0.] * (4*(n+11))
        # A convolution scatter, deliberately not the polyphase dot product used in Zig.
        for i,x in enumerate(xs):
            if x == 0: continue
            for tap,row in enumerate(FIR):
                base = (i+tap)*4
                for p,c in enumerate(row): out[base+p] += x*c
        peaks.append(max(max(map(abs,out)),max(map(abs,xs))))
    powers = []
    for xs in chans:
        k = filt(filt(xs,B[0],A[0]),B[1],A[1])
        powers.append([v*v for v in k])
    blocks = []
    for start in range(0,n-19200+1,4800):
        blocks.append(math.fsum(w*math.fsum(p[start:start+19200])/19200 for p,w in zip(powers,weights)))
    above_abs = [p for p in blocks if p > 0 and -0.691+10*math.log10(p) > -70]
    relative = None
    kept = []
    if above_abs:
        relative = -0.691+10*math.log10(math.fsum(above_abs)/len(above_abs))-10
        kept = [p for p in above_abs if -0.691+10*math.log10(p) > relative]
    all_values = [x for xs in chans for x in xs]
    sample_peak = max(map(abs,all_values))
    tp = max(peaks)
    return dict(sample_peak=sample_peak, true_peak=tp,
                true_peak_dbtp=20*math.log10(tp) if tp else 0.,
                rms=math.sqrt(math.fsum(x*x for x in all_values)/len(all_values)),
                channel_rms=[math.sqrt(math.fsum(x*x for x in xs)/n) for xs in chans],
                dc=[math.fsum(xs)/n for xs in chans],
                loudness_state='measured' if kept else ('silence' if blocks else 'insufficient_duration'),
                integrated_lufs=-0.691+10*math.log10(math.fsum(kept)/len(kept)) if kept else 0.,
                blocks=len(blocks), absolute_gated_blocks=len(above_abs), relative_gated_blocks=len(kept))

def tone(freq,amp=0.5,n=48000,phase=0):
    return [amp*math.sin(2*math.pi*freq*i/FS+phase) for i in range(n)]

def f32(xs):
    b=struct.pack('<'+'f'*len(xs),*xs)
    return list(struct.unpack('<'+'f'*len(xs),b))

cases=[]
def add(name,chans,layout,mask,weights,formula):
    chans=list(map(f32,chans))
    values=[chans[c][i] for i in range(len(chans[0])) for c in range(len(chans))]
    data=struct.pack('<'+'f'*len(values),*values)
    (ROOT/(name+'.f32le')).write_bytes(data)
    result=reference(chans,weights)
    cases.append(dict(name=name,layout=layout,mask=mask,channels=len(chans),frames=len(chans[0]),weights=weights,
                      formula=formula,sha256=hashlib.sha256(data).hexdigest(),**result))
    print(name,result['true_peak_dbtp'],result['integrated_lufs'],flush=True)

add('silence',[[0.]*19200],'mono',4,[1.],'0')
add('sine997',[tone(997)],'mono',4,[1.],'0.5*sin(2*pi*997*n/48000), 48000 frames')
add('stereo997',[tone(997,0.1),tone(997,0.1)],'stereo',3,[1.,1.],'dual-mono 0.1*sin(2*pi*997*n/48000)')
add('dc',[[0.002]*19200],'mono',4,[1.],'constant 0.002')
add('intersample',[[0.9,0.9,-0.9,-0.9]*4800],'mono',4,[1.],'[0.9,0.9,-0.9,-0.9] repeated')
add('impulse',[[0.]+[0.9]+[0.]*94],'mono',4,[1.],'single 0.9 impulse at frame 1, length96')
add('high_periodic',[tone(8000,0.9,19200,0.3)],'mono',4,[1.],'0.9*sin(2*pi*8000*n/48000+0.3)')
add('gated',[tone(997,0.2,48000)+tone(997,0.00001,48000)+tone(997,0.002,48000)+[0.]*48000],'mono',4,[1.],'successive1s997Hz0.2,0.00001,0.002,silence')
# Each channel independently active gives an external speaker-weight oracle.
for layout,mask,weights in [('surround_5_1',63,[1,1,1,0,1.41,1.41]),('surround_7_1',1599,[1,1,1,0,1,1,1.41,1.41])]:
    xs=tone(997,0.1,19200)
    for c in range(len(weights)):
        chans=[[0.]*19200 for _ in weights]
        chans[c]=xs
        add(f'{layout}_ch{c}',chans,layout,mask,weights,f'only canonical channel{c}:0.1*sin(2*pi*997*n/48000)')

# Analytic transfer-function check, independent from recurrence and fixture reports.
z=cmath.exp(-2j*math.pi*997/FS)
h=1
for b,a in zip(B,A): h*=sum(b[i]*z**i for i in range(3))/sum(a[i]*z**i for i in range(3))
analytic=-0.691+10*math.log10(0.5**2/2*abs(h)**2)
assert abs(cases[1]['integrated_lufs']-analytic)<0.01
out=dict(version=1,standard='ITU-R BS.1770-5',sample_rate=FS,analytic_997_half_peak_lufs=analytic,cases=cases)
(ROOT/'oracle.json').write_text(json.dumps(out,indent=2,allow_nan=False)+'\n')
# All executable source and analytic PCM is original under the repository license.
module = '// Original analytic fixtures. See LICENSES.toml and generate_oracle.py.\npub const oracle = @embedFile("oracle.json");\npub const policy = @embedFile("quality-policy.toml");\npub const Case = struct { name: []const u8, pcm: []const u8 };\npub const cases = [_]Case{\n'
for case in cases:
    module += '    .{ .name = "' + case['name'] + '", .pcm = @embedFile("' + case['name'] + '.f32le") },\n'
module += '};\n'
(ROOT/'fixture.zig').write_text(module)
files=['generate_oracle.py','quality-policy.toml','oracle.json','fixture.zig']+[c['name']+'.f32le' for c in cases]
license_lines=['version = 1','license = "MIT"','copyright = "Copyright (c) 2026 in dreaming"','source = "Original analytic Bugu fixtures; no recorded media or third-party implementation"','generator = "python3 tests/fixtures/sme/audio-quality/generate_oracle.py"','standard_url = "https://www.itu.int/rec/R-REC-BS.1770-5-202311-I/en"','']
for file in files:
    license_lines += ['[[files]]',f'path = "{file}"',f'sha256 = "{hashlib.sha256((ROOT/file).read_bytes()).hexdigest()}"','']
(ROOT/'LICENSES.toml').write_text('\n'.join(license_lines))
