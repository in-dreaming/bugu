#!/usr/bin/env python3
"""Read-only independent TOML/source identity oracle AFTER HTTP owners close.
Usage: python THIS acceptance/report.json
No native invocations; does not claim runtime mix-quality or device qualification.
"""
import hashlib,json,sys,tomllib
from pathlib import Path
assert __debug__, 'Assertions must remain enabled'
def sha(p): return hashlib.sha256(Path(p).read_bytes()).hexdigest()
report=Path(sys.argv[1]);r=json.loads(report.read_text());assert r['status']=='passed' and r['allOwnersClosed']
results=[]
for u in r['updates']:
    old,new=Path(u['original']),Path(u['output'])
    a=tomllib.loads((old/'project.toml').read_text());b=tomllib.loads((new/'project.toml').read_text())
    assert len(a['sounds'])==len(b['sounds'])==16
    target=u['manifest']['soundId'];retained=0
    for before,after in zip(a['sounds'],b['sounds']):
        assert before['id']==after['id'] and before['source']==after['source']
        if after['id']==target:
            expected=json.loads(json.dumps(before));expected['source_import']['source_hash']=u['manifest']['sha256']
            assert after==expected, 'Only selected source import hash may change'
            assert sha(new/after['source'])==u['manifest']['sha256']
            assert (new/after['source']).read_bytes()==Path(next(p['prepared'] for p in r['preparations'] if p['bpm']==u['bpm'])).read_bytes()
        else:
            assert before==after and (old/before['source']).read_bytes()==(new/after['source']).read_bytes();retained+=1
    assert retained==15
    for key in ['tempos','tempo_spans','tempo_meters','beat_groups','tempo_queries','tempo_tick_frames','beats','bars','anchors','segments','cues','states','initial_state']:
        assert a.get(key)==b.get(key), key
    assert sha(new/'project.toml')==u['after']['draft_sha256']==u['receipt']['after_project_sha256']
    assert (old/'author-spec.json').read_bytes()==(new/'author-spec.json').read_bytes()
    for tag in ['continued','build','import-build']:
        build=next(x for x in r['builds'] if x['name']==f"tempo-{u['bpm']}-{tag}")
        # Continued audition's project is the fresh replacement source; following saves retain it.
        project=Path(build['project']);c=tomllib.loads((project/'project.toml').read_text());assert c['sounds']==b['sounds']
        assert (project/'media-source-ledger.json').read_bytes()==(new/'media-source-ledger.json').read_bytes()
        for sound in b['sounds']:assert (project/sound['source']).read_bytes()==(new/sound['source']).read_bytes()
    results.append(dict(bpm=u['bpm'],retainedSources=retained,onlySelectedSourceImportHashChanged=True,tempoAndSegmentsPreserved=True,continuedMediaBytesAndLedgerPreserved=True))
output=report.with_name('source-oracle.json');output.write_text(json.dumps({'status':'passed','reportSha256':sha(report),'checks':results,'nativeInvocations':0},indent=2)+'\n')
print('PASS independent TOML/source import and retained bytes/ledger oracle')
