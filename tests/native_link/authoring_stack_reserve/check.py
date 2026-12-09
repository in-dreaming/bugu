#!/usr/bin/env python3
"""Static target contract; optionally check an actual Windows PE32+ image."""
import argparse
from pathlib import Path
import struct

p = argparse.ArgumentParser()
p.add_argument('--pe', type=Path)
a = p.parse_args()
root = Path(__file__).resolve().parents[3]
source = (root / 'tools/sme_authoring/app/CMakeLists.txt').read_text()
msvc = source.split('if(MSVC)', 1)[1].split('else()', 1)[0]
assert 'target_link_options(sme-authoring PRIVATE "/STACK:8388608")' in msvc
assert 'target_link_options(sme-authoring PRIVATE "/NODEFAULTLIB:libcmt")' in msvc
assert source.count('/STACK:') == 1
assert 'CMAKE_EXE_LINKER_FLAGS' not in source
print('Static CMake source contract passed (not CMake generation).')
if a.pe:
    data = a.pe.read_bytes()
    assert data[:2] == b'MZ'
    pe = struct.unpack_from('<I', data, 0x3c)[0]
    assert data[pe:pe+4] == b'PE\0\0'
    optional = pe + 24
    assert struct.unpack_from('<H', data, optional)[0] == 0x20b
    reserve, commit = struct.unpack_from('<QQ', data, optional + 72)
    assert (reserve, commit) == (8388608, 4096), (reserve, commit)
    print(f'PE32+ stack reserve={reserve}, commit={commit}; no execution performed.')
