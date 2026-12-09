#!/usr/bin/env python3
"""Original CC0 analytic media; Python standard library only, no codec dependency."""
from pathlib import Path
import struct, math, hashlib, json
root = Path(__file__).resolve().parent
records=[]
for name, rate, channels, frames in [('mono',48000,1,2400),('stereo',48000,2,2400),('src44100',44100,1,2205),('dc',48000,1,2400),('short',48000,1,96),('explicit3',48000,3,2400)]:
    pcm=b''.join(struct.pack('<h', int(round(32768*(0.03 if name=='dc' else 0.15*math.sin(2*math.pi*1000*f/rate))))) for f in range(frames) for c in range(channels))
    fmt=struct.pack('<HHIIHH',1,channels,rate,rate*channels*2,channels*2,16)
    if name=='explicit3':
        fmt=struct.pack('<HHIIHHHHI',0xfffe,channels,rate,rate*channels*2,channels*2,16,22,16,7)+bytes.fromhex('0100000000001000800000aa00389b71')
    body=b'WAVEfmt '+struct.pack('<I',len(fmt))+fmt+b'data'+struct.pack('<I',len(pcm))+pcm
    wav=b'RIFF'+struct.pack('<I',len(body))+body
    path=root/f'{name}.wav'; path.write_bytes(wav)
    records.append(dict(file=path.name, sha256=hashlib.sha256(wav).hexdigest(), source_rate=rate,channels=channels,source_frames=frames,target_frames=round(frames*48000/rate),license='CC0-1.0'))
(root/'manifest.json').write_text(json.dumps(records,indent=2)+'\n')
