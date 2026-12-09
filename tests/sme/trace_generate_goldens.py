#!/usr/bin/env python3
"""Independent v2 LE specification vectors; serialization fixtures, not runtime evidence.
Only writes TASK004 extension golden files beside this script; never calls Zig's codec.
"""
import hashlib
import struct
from pathlib import Path

ROOT = Path(__file__).resolve().parent

def pack(fmt, *values):
    return struct.pack('<' + fmt, *values)

def digest(data):
    return hashlib.sha256(data).digest()

def header():
    return pack('HII32sQQ32sIIHHQQ32sHH?', 2, 1, 1, bytes([1])*32, 1, 7,
                bytes([2])*32, 48000, 256, 1, 0, 1, 1, bytes([3])*32, 1, 1, True)

def recording(magic, rows):
    return magic + header() + pack('I', len(rows)) + b''.join(pack('H', len(row)) + row for row in rows)

def identity():
    return pack('HHQQ32s', 1, 0, 1, 1, bytes([7])*32)

BANK = b'bank resource hash fixture, not a compiled MusicBank'
MAP = b'migration resource hash fixture, not a runtime MigrationMap'
SNAPSHOT = b'snapshot resource hash fixture, not a runtime capture'

def bank():
    return identity() + pack('Q',len(BANK)) + digest(BANK)

def migration():
    return pack('H32sQQQ',1,bytes([8])*32,1,1,99) + pack('Q',len(MAP)) + digest(MAP) + pack('Q',0)

def snapshot():
    return pack('HQ',1,len(SNAPSHOT)) + digest(SNAPSHOT) + pack('QQQ',1,1,128)

def position(tick, order):
    return pack('QQQ',256,tick,order)

def lifecycle(tag, payload, order):
    return position(1,order)+pack('HQQQQQH',7,order+1,1,1,order,1,tag)+payload

def intent(operation, order):
    policy=pack('BBBQ',1,0,1,512)
    return position(2,order)+pack('HQQQQQQB',8,1,1,1,0,1,1,operation)+identity()+bank()+pack('B',1)+migration()+policy

def preparation():
    return position(3,0)+pack('HQQQQQBB',9,1,1,9,1,1,2,2)+bank()+pack('B',1)+migration()+pack('B',1)+snapshot()+pack('H',0)

def readiness():
    facts=pack('QQQQQQQ',1,2,1,1,1,1,1)+bytes([3])*32+pack('II',0,0)
    facts+=pack('QQQQQQIBQI',0,0,0,4096,240,240,1,1,48000,1)
    projection=pack('BQQQB',1,736,128,4096,0)
    return position(3,1)+pack('H',10)+facts+projection

rows=[
    lifecycle(1,pack('BQQ',3,7,1)+bytes([3])*32,0),
    lifecycle(2,bank(),1),
    lifecycle(4,identity()+pack('Q',1),2),
    lifecycle(5,identity(),3),
    lifecycle(6,snapshot()+identity()+pack('B',1)+migration()+pack('Q',256),4),
    lifecycle(3,identity(),5),
    lifecycle(7,b'',6),
    intent(1,0),intent(2,1),preparation(),readiness(),
]
(ROOT/'replay_lifecycle_v2.golden').write_bytes(recording(b'SMERPL02',rows))

# A canonical event row, followed by a generation no-op transaction row.
event=pack('HH',1,9)
event+=b''.join(pack('Q',v) for v in [1,0,1,0,0,0,0,0,0,0,0])
event+=pack('IIBBI',0,0,0,0,0)+pack('QQQI',0,1,1,0)
event+=b''.join(pack('Q',v) for v in [1,1,1,0,0,0,0,0,0,0,0,0,0,0,0,0,0])
event+=pack('iiHHQQBBII',0,0,1,0,0,0,0,0,0,0)
transaction=pack('HBBQQQQQ',2,8,7,1,1,2,256,256)
transaction+=pack('B',1)+identity()+pack('B',1)+identity()
transaction+=pack('QQQQ',1,1,1,1)+pack('B',0) # no migration
transaction+=pack('BBBB',1,1,0,0) # present next_bar policy, no cue/not-before
transaction+=pack('B',0)+pack('QQQIIIIQQQQHH',0,0,0,0,0,0,0,0,0,0,0,1,0)
(ROOT/'trace_mixed_v2.golden').write_bytes(recording(b'SMESCH02',[event,transaction]))
