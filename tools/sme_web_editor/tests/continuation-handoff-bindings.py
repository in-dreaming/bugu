#!/usr/bin/env python3
"""Independent static continuation intentions and source-catalog/receipt bindings.
No native launch, no expected-value derivation from observed product output.
"""
import json,sys,hashlib
from pathlib import Path
root=Path(sys.argv[1]); read=lambda p:json.loads(Path(p).read_text())
STATES=['explore','tension','combat','dialogue'];STEMS=['harmony','bass','motif','percussion']
LAYERS=[dict(id=f'layer-{i*4+j}-{stem}',sound=f'sound-{i*4+j}-{stem}',gainDb=-12 if i==0 and j==1 else 0,segment=f'segment-{i}-{state}') for i,state in enumerate(STATES) for j,stem in enumerate(STEMS) if i*4+j!=0]
EDGES=[dict(id=f'edge-{i}-{state}',**{'from':state,'to':STATES[i+1]}) for i,state in enumerate(STATES[:-1])]
report=read(root/'report.json');assert report['status']=='passed';assert len(report['builds'])==2
for name in ['ordinary','cue']:
    q=read(root/f'{name}-custom-quality-input.json');s=q['session'];d=s['draft']
    assert d['edges']==EDGES and d['route']['state_ids']==STATES
    assert d['author_layout']=={'schema':'bugu.sme.canvas-layout/v1','positions':[{'state':'explore','x':222,'y':333}]}
    assert [dict(id=l['id'],sound=l['sound_id'],gainDb=l['gain_db'],segment=st['segment_id']) for st in d['states'] for l in st['layers']]==LAYERS
    assert (d['cue_timing']['states'][0]['tick'] if name=='cue' else None)==(3001 if name=='cue' else None)
    cat=read(root/f'{name}-catalog.json');assert cat['revision']==s['revision'];assert cat['draftSha256']==d['draft_sha256'];assert cat['planSha256']==d['plan_sha256'];assert len(cat['sources'])==16
    prov=read(Path(q['project'])/'source-provenance.json');rows={row['sound']:row for row in prov['sources']}
    for src in cat['sources']:
        retained=rows[src['soundId']];assert src['fileSha256']==retained['sha256'];assert src['relativePath']==retained['path'];assert src['fileBytes']==retained['bytes']
        expected=[dict(stateId=st['id'],stateName=st['name'],segmentId=st['segment_id'],layerId=l['id'],layerName=l['name'],gainDb=l['gain_db']) for st in d['states'] for l in st['layers'] if l['sound_id']==src['soundId']]
        assert src['assignments']==expected
        assert src['declaration']=='not_recorded' # Catalog ledger declaration is not recipe license provenance.
    assert cat['sources'][0]['assignments']==[]
    quality=q['operation']['buildQuality'];assert quality['bankGeneration']==1 and quality['sourceGeneration']==1
    cp=next(c for c in report['checkpoints'] if c['label']==name+'-continue-editing-copy')
    assert cp['afterDraft']['generation']==0 and cp['afterDraft']['can_undo'] is False and cp['afterDraft']['can_redo'] is False
    assert cp['afterDraft']['author_layout']=={'schema':'bugu.sme.canvas-layout/v1','positions':[{'state':'explore','x':123,'y':456}]}
    assert cp['beforeDraft']['can_redo'] is True
    assert cp['receipt']['original_modified'] is False and cp['receipt']['old_history_migrated'] is False
out={'status':'passed','profiles':2,'staticTopologyLayoutLayersAndCue':True,'catalogSources':32,'catalogAssignments':30,'recipeDeclarationsRetained':32,'catalogLedgerDeclaration':'not_recorded; not equivalent to recipe license provenance','checkpointSourceGeneration':0,'finalSavedSourceGeneration':1,'bankGeneration':1}
(root/'independent-bindings.json').write_text(json.dumps(out,indent=2)+'\n');print(json.dumps(out))
