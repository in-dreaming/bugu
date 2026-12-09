#!/usr/bin/env python3
# SPDX-License-Identifier: CC0-1.0
"""Independent media fixture generator. ffmpeg is TEST TOOLING ONLY.
Production Bugu compiler/runtime never launches an external codec process.
"""
from pathlib import Path
import hashlib, json, math, struct, subprocess
ROOT=Path(__file__).resolve().parent
VERSION='ffmpeg version 7.1.5-0+deb13u1'
assert subprocess.check_output(['ffmpeg','-version'],text=True).startswith(VERSION)
def normalize_serial(path):
    data=bytearray(path.read_bytes()); p=0
    while p<len(data):
        n=data[p+26]; end=p+27+n+sum(data[p+27:p+27+n])
        struct.pack_into('<I',data,p+14,0x534D4501)
        data[p+22:p+26]=bytes(4)
        crc=0
        for value in data[p:end]:
            crc ^= value<<24
            for _ in range(8): crc=((crc<<1)^(0x04C11DB7 if crc&0x80000000 else 0))&0xffffffff
        struct.pack_into('<I',data,p+22,crc); p=end
    path.write_bytes(data)
files=[]
for name,channels,layout in [('mono',1,'mono'),('stereo',2,'stereo'),('surround51',6,'5.1'),('surround71',8,'7.1')]:
    frames=120017 if channels==1 else 14413
    pcm=bytearray()
    for i in range(frames):
        for c in range(channels):
            frequency=60 if channels>2 and c==3 else 220+110*c
            # Exact s24 input range, independently generated deterministic oracle.
            amplitude=0.08+0.012*c
            v=round(amplitude*8388608*math.sin(2*math.pi*frequency*i/48000))/8388608
            pcm.extend(struct.pack('<f',v))
    raw=ROOT/f'{name}.source.f32le'; raw.write_bytes(pcm)
    encoded=ROOT/f'{name}.opus'; oracle=ROOT/f'{name}.decoded.f32le'
    command=['ffmpeg','-hide_banner','-loglevel','error','-fflags','+bitexact','-f','f32le','-ar','48000','-ac',str(channels),'-channel_layout',layout,'-i',str(raw),'-map_metadata','-1','-c:a','libopus','-application','audio','-frame_duration','20','-b:a',str(64000*channels),'-vbr','off','-compression_level','10','-flags:a','+bitexact','-y',str(encoded)]
    subprocess.run(command,check=True)
    normalize_serial(encoded)
    subprocess.run(['ffmpeg','-hide_banner','-loglevel','error','-i',str(encoded),'-f','f32le','-acodec','pcm_f32le','-y',str(oracle)],check=True)
    assert oracle.stat().st_size == frames*channels*4
    for file in (raw,encoded,oracle):
        files.append(dict(file=file.name,bytes=file.stat().st_size,sha256=hashlib.sha256(file.read_bytes()).hexdigest(),channels=channels,frames=frames))
(ROOT/'manifest.json').write_text(json.dumps(dict(generator='generate.py',encoder='ffmpeg 7.1.5 / libopus 1.5.2',rate=48000,files=files),indent=2)+'\n')
lines=['# Analytic PCM and codec-produced media are dedicated to CC0-1.0.', '# Generation is optional test tooling, never the production codec.', 'generator = "python3 tests/fixtures/sme/opus/generate.py"', 'source_url = "repo:tests/fixtures/sme/opus/generate.py"', 'license_url = "https://creativecommons.org/publicdomain/zero/1.0/"']
for f in files:
    lines+=['','[[fixture]]',f'path = "{f["file"]}"','license = "CC0-1.0"','copyright = "2026 Bugu contributors; dedicated to the public domain"',f'sha256 = "{f["sha256"]}"','source_url = "repo:tests/fixtures/sme/opus/generate.py"']
(ROOT/'LICENSES.toml').write_text('\n'.join(lines)+'\n')

# Preserve the separately generated TASK003 golden without regenerating it.
bank=(ROOT.parent/'minimal-v1'/'silence-mono-48k.opus').read_bytes()
assert hashlib.sha256(bank).hexdigest()=='871e0dab619e4740420c60cac672a369522019a441e282e70b98936cd6ebad14'
(ROOT/'bank-silence-mono.opus').write_bytes(bank)
with (ROOT/'LICENSES.toml').open('a') as f:
    f.write('\n[[fixture]]\npath = "bank-silence-mono.opus"\nlicense = "CC0-1.0"\ncopyright = "2026 Bugu contributors; dedicated to the public domain"\nsha256 = "871e0dab619e4740420c60cac672a369522019a441e282e70b98936cd6ebad14"\nsource_url = "repo:tests/fixtures/sme/minimal-v1/generate_media.py"\ngenerator = "Copy the independently verified TASK003 476-byte Opus fixture"\n')
