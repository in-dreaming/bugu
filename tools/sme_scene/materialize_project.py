#!/usr/bin/env python3
"""Prepare two bounded author Projects from retained, licensed example WAVs.
Does not compile, generate audio, run a target, fetch, or claim user-uploaded media.
Each invocation creates one fresh <=16 MiB project; run the two stages sequentially.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import struct
import tomllib

REPO = Path(__file__).resolve().parents[2]
TEMPLATE = REPO / 'examples/sme/owned-scene-cycle-v1/project.toml'
SCRIPT = REPO / 'examples/sme/owned-scene-cycle-v1/scene-script-v1.json'
TEMPLATE_SHA = '35663b6d704f5fa9e3b6e19446c208682ae1bcb85ac0cacafb1005e2c05a869a'
SCRIPT_SHA = 'c6eed81a4b9cde3ab584e04a78e16e22b7298e7ac10e4781b830fb37d85e26b5'
CAP = 16 * 1024 * 1024
AUDIO_BYTES = 12288704
SCENES = ('explore','tension','combat','dialogue')
STEMS = ('harmony','bass','motif','percussion')
VARIANTS = ('compatibility','harbor')
LICENSES = ('LICENSE','LICENSES/NOTICE.md','LICENSES/assets.toml')
LICENSE_HASHES = ('96fe9a6bfb048caffc33f3000d73afa1dc8e00c9a694e9c159947ebd9691f9c1',
 '1f55be5fe37df05917f699aba9a689a3f24ed5a527194beec8bcbca5fe4eb399',
 'db668bb73fe1ce2ca0b1a1edddc619d0e33256aada32e9b92711f5b0eef391c6')


def require(ok, message):
    if not ok: raise ValueError(message)


def sha(raw): return hashlib.sha256(raw).hexdigest()


def reject_duplicates(pairs):
    result={}
    for key,value in pairs:
        require(key not in result,'duplicate JSON key')
        result[key]=value
    return result


def json_bytes(value): return (json.dumps(value,indent=2,ensure_ascii=False)+'\n').encode()


def ordinary(path, directory=False):
    path=Path(path).absolute()
    for part in (path,*path.parents):
        info=part.lstat()
        require(not stat.S_ISLNK(info.st_mode),'symlink prohibited: '+str(part))
    require(path.is_dir() if directory else path.is_file(),'ordinary file/directory required')
    return path.resolve(strict=True)


def read(path, cap):
    path=Path(path).absolute()
    require(type(cap) is int and cap>=0,'bounded read cap')
    parts=path.parts
    fd=os.open(parts[0],os.O_RDONLY|os.O_DIRECTORY)
    try:
        for part in parts[1:-1]:
            child=os.open(part,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=fd)
            os.close(fd);fd=child
        source=os.open(parts[-1],os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=fd)
        try:
            info=os.fstat(source)
            require(stat.S_ISREG(info.st_mode) and info.st_size<=cap,'ordinary bounded source')
            with os.fdopen(source,'rb',closefd=False) as stream: raw=stream.read(cap+1)
            after=os.fstat(source)
            fields=('st_dev','st_ino','st_size','st_mtime_ns','st_ctime_ns')
            require(len(raw)<=cap and len(raw)==info.st_size and all(getattr(info,k)==getattr(after,k) for k in fields),'actual read cap/stable source')
            return raw
        finally: os.close(source)
    finally: os.close(fd)


def transform(template, script_bytes, variant):
    require(variant in VARIANTS,'known variant')
    original=tomllib.loads(template.decode())
    require(type(original.get('sounds')) is list and len(original['sounds'])==16 and type(original.get('states')) is list and len(original['states'])==4 and type(original.get('transitions')) is list and len(original['transitions'])==4,'bounded original graph')
    script=json.loads(script_bytes)
    labels=SCENES if variant=='compatibility' else ('harbor','squall','boarding','parley')
    mapping={}
    replacements={}
    selected={}
    if variant=='harbor':
        for table,items in original.items():
            # Profile binding hashes include platform key.id and name index.
            # Keep this immutable qualified platform; rename content, not ABI.
            if table=='platforms': continue
            if isinstance(items,list):
                for item in items:
                    if isinstance(item,dict) and isinstance(item.get('id'),str):
                        name=item['id']
                        new=name
                        for old,label in zip(SCENES,labels): new=new.replace(old,label)
                        if new==name: new='harbor-'+name
                        mapping[name]=new
        replacements.update(mapping)
    old_sounds={s['id']:s for s in original['sounds']}
    # A different actual four-group order, not just different public labels.
    source_groups=SCENES if variant=='compatibility' else ('explore','dialogue','tension','combat')
    for old_scene,source_scene in zip(SCENES,source_groups):
        for stem in STEMS:
            old=old_scene+'-'+stem; chosen=source_scene+'-'+stem
            new=mapping.get(old,old)
            selected[new]=old_sounds[chosen]
            replacements['audio/'+old+'.wav']='audio/'+new+'.wav'
            replacements[old_sounds[old]['source_import']['source_hash']]=old_sounds[chosen]['source_import']['source_hash']
    def replace(match):
        token=json.loads(match.group(0))
        return json.dumps(replacements.get(token,token),ensure_ascii=False)
    text=re.sub(r'"(?:[^"\\]|\\.)*"',replace,template.decode())
    if variant=='harbor':
        require(text.count('generation=207')==1,'exact template generation')
        text=text.replace('generation=207','generation=309',1)
    project=tomllib.loads(text)
    for action in script['actions']:
        if action['scene'] is not None:
            action['scene']=labels[SCENES.index(action['scene'])]
    spec={'schema':'bugu.sme.scene-author/v1',
          'scenes':[{'label':label,'state':mapping.get(old,old)} for old,label in zip(SCENES,labels)],
          'transitions':[mapping.get(t['id'],t['id']) for t in original['transitions']],
          'script':'scene-script-v1.json'}
    require(project['initial_state']==spec['scenes'][0]['state'],'real initial state')
    sources=[]
    for sound in project['sounds']:
        old=selected[sound['id']]
        require(sound['source_import']['source_hash']==old['source_import']['source_hash'],'source hash remapping')
        sources.append(dict(sound=sound['id'],path=sound['source'],original_path=old['source'],sha256=sound['source_import']['source_hash'],bytes=768044))
    return text.encode(),json_bytes(script),json_bytes(spec),sources


def prepare(original, variant, out):
    original=ordinary(original,True)
    out=Path(out).absolute(); out=ordinary(out.parent,True)/out.name
    require(out.name not in ('','.','..'),'ordinary output basename')
    require(not out.exists() and not out.is_symlink(),'fresh output required')
    require(not out.is_relative_to(original) and not original.is_relative_to(out),'disjoint input/output')
    template,script=read(TEMPLATE,128*1024),read(SCRIPT,16*1024)
    require(sha(template)==TEMPLATE_SHA and sha(script)==SCRIPT_SHA,'frozen template inputs')
    project,script,spec,sources=transform(template,script,variant)
    retained=read(original/'materialization-v1.json',128*1024)
    receipt=json.loads(retained,object_pairs_hook=reject_duplicates)
    require(type(receipt) is dict and receipt.get('schema')=='bugu.sme.owned-scene-cycle-materialization/v1' and type(receipt.get('audio_bytes')) is int and receipt['audio_bytes']==AUDIO_BYTES,'original materialization receipt')
    entries=receipt.get('files')
    require(type(entries) is list and all(type(x) is dict for x in entries),'source receipt records')
    inventory={x['path']:x for x in entries}
    require(len(inventory)==len(entries),'unique source receipt paths')
    payload={'project.toml':project,'scene-script-v1.json':script,'scene-author-v1.json':spec}
    for item in sources:
        raw=read(original/item['original_path'],768044)
        require(len(raw)==768044 and sha(raw)==item['sha256'],'exact retained WAV')
        require(raw[:4]==b'RIFF' and raw[8:16]==b'WAVEfmt ' and raw[36:40]==b'data' and
                struct.unpack_from('<I',raw,4)[0]==len(raw)-8 and struct.unpack_from('<I',raw,16)[0]==16 and
                struct.unpack_from('<HHIIHH',raw,20)==(1,1,48000,96000,2,16) and struct.unpack_from('<I',raw,40)[0]==768000,
                'canonical retained mono PCM16')
        require(inventory[item['original_path']]['sha256']==item['sha256'] and inventory[item['original_path']]['bytes']==len(raw),'original receipt WAV binding')
        payload[item['path']]=raw
    for name,expected in zip(LICENSES,LICENSE_HASHES):
        raw=read(original/name,128*1024)
        require(inventory[name]['sha256']==sha(raw)==expected and inventory[name]['bytes']==len(raw),'license provenance')
        payload[name]=raw
    provenance=dict(schema='bugu.sme.scene-project-provenance/v1',variant=variant,
       origin='retained MIT Lantern example materials; not newly uploaded user music',
       original_materialization_sha256=sha(retained),template_sha256=TEMPLATE_SHA,
       author_project_sha256=sha(project),script_sha256=sha(script),spec_sha256=sha(spec),
       source_audio_bytes=AUDIO_BYTES,sources=sources,
       files=[dict(path=name,bytes=len(raw),sha256=sha(raw)) for name,raw in sorted(payload.items())],
       generated_audio=False,compiled_bank=False,runtime_executed=False)
    payload['source-provenance.json']=json_bytes(provenance)
    require(sum(map(len,payload.values()))<=CAP,'single project16MiB budget')
    out.mkdir(exist_ok=False)
    try:
        for name,raw in payload.items():
            target=out/name; target.parent.mkdir(parents=True,exist_ok=True)
            with target.open('xb') as stream: stream.write(raw)
        (out/'markers').mkdir()
        for name,raw in payload.items(): require(read(out/name,len(raw))==raw,'written byte verification')
    except BaseException:
        # Preserve partial output for diagnosis; never delete another project.
        raise
    return dict(status='prepared_source_only',path=str(out),variant=variant,files=len(payload),
                audio_bytes=AUDIO_BYTES,total_bytes=sum(map(len,payload.values())),provenance_sha256=sha(payload['source-provenance.json']))


if __name__=='__main__':
    parser=argparse.ArgumentParser()
    parser.add_argument('--original',type=Path,required=True)
    parser.add_argument('--variant',choices=VARIANTS,required=True)
    parser.add_argument('--out',type=Path,required=True)
    args=parser.parse_args()
    print(json.dumps(prepare(args.original,args.variant,args.out),indent=2))
