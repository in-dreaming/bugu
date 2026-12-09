#!/usr/bin/env python3
"""Independent authored-source and pinned PCM qualification for checkpoint workflow.
Usage: project-checkpoint-workflow.oracles.py WORKFLOW_REPORT_JSON ORACLE_PIN_JSON
No native compilation. Each native process is bounded and reaped in this owner.
"""
import hashlib
import importlib.util
import json
from pathlib import Path
import sys
import tomllib

spec=importlib.util.spec_from_file_location('audition_oracle',Path(__file__).with_name('draft-audition-workflow.oracles.py'))
base=importlib.util.module_from_spec(spec);spec.loader.exec_module(base)
sha,persist,invoke,arguments,verify=base.sha,base.persist,base.invoke,base.arguments,base.verify

def source(b,intentions,recipe):
    p=tomllib.loads((Path(b['project'])/'project.toml').read_text())
    assert [x['id'] for x in p['states']]==intentions['states']
    layout=json.loads(next(x['value'] for x in p['author_metadata'] if x['id']=='bugu.canvas-layout.v1'))
    xy=(123,456) if b['name'].endswith(('-before','-after')) else (222,333)
    assert layout=={'schema':'bugu.sme.canvas-layout/v1','positions':[{'state':'explore','x':xy[0],'y':xy[1]}]}
    assert [{'id':x['id'],'sound':x['sound'],'gainDb':x['gain_db'],'segment':x['segment']} for x in p['layers']]==intentions['editedLayers']
    assert [x['layers']['count'] for x in p['segments']]==intentions['editedCounts']
    edges=[{'id':f'edge-{i}-{s}','from':s,'to':intentions['states'][(i+1)%4]} for i,s in enumerate(intentions['states'])]
    edges += [{'id':'audition-explore-combat','from':'explore','to':'combat'},{'id':'audition-tension-dialogue','from':'tension','to':'dialogue'}]
    assert [{k:x[k] for k in ['id','from','to']} for x in p['transitions']]==edges
    assert [x['tick'] for x in p['cues'] if x['kind']=='exit']==(intentions['cueTicks'] if b['name'].startswith('cue-') else [3840]*4)
    stems=[x for s in json.loads(recipe.read_text())['scenes'] for x in s['stems']]
    assert len(p['sounds'])==len(stems)==16
    for i,(sound,stem) in enumerate(zip(p['sounds'],stems)):
        assert sound['id']==f"sound-{i}-{stem['name']}"
        assert sound['source']==f"audio/stem-{i}-{stem['name']}.wav"
        assert (Path(b['project'])/sound['source']).read_bytes()==(recipe.parent/stem['path']).read_bytes()
    assert not any(x['sound']=='sound-0-harmony' for x in p['layers'])
    return {'name':b['name'],'allAuthoredLayersEdgesCueAnd16MediaChecked':True,'unassignedSoundRetained':True}

def main():
    assert len(sys.argv)==3,__doc__
    report_path,pin_path=map(lambda p:Path(p).resolve(),sys.argv[1:]);report=json.loads(report_path.read_text());pin=json.loads(pin_path.read_text())
    assert report['status']=='passed' and report['allOwnersAndNativeClosedAndAbsent']
    assert sha(pin['path'])==pin['sha256'];assert Path(pin['path']).read_bytes()[:4]==b'\x7fELF'
    intentions=json.loads((report_path.parent/'test-intentions.json').read_text());recipe=Path(json.loads((report_path.parent/'input-identities.json').read_text())['recipeV1'])
    expected={f'{p}-{s}' for p in ['ordinary','cue'] for s in ['before','after','continued-draft','saved','imported']}
    assert {b['name'] for b in report['builds']}==expected
    root=report_path.parent/'independent-checkpoint-oracles';root.mkdir(mode=0o700)
    results=[];negatives=[];sources=[]
    try:
        for b in report['builds']:
            assert b['intendedStateIds']==intentions['branchA'];assert json.loads(Path(b['expectedRoute']).read_text())==intentions['branchA']
            assert b['expectedStateTrackCounts']==intentions['editedCounts'];assert b['allExpectedLayers']==intentions['editedLayers']
            assert sha(Path(b['render'])/'output.wav')==b['wavSha256'];sources.append(source(b,intentions,recipe))
            for i,layer in enumerate(b['expectedLayers']):
                name=f"{b['name']}-track-{i}";output=root/(name+'.json');args=arguments(pin['path'],b,layer,b['expectedRoute'],output);persist(root/(name+'-argv.json'),args)
                code=invoke(args,root/(name+'.log'));assert code==0,(name,code);e=json.loads(output.read_text());metrics=verify(e,b)
                results.append({'name':name,'report':str(output),'sha256':sha(output),'metrics':metrics});persist(root/'progress.json',{'results':results,'negatives':negatives,'sources':sources})
            if b['name'].endswith('-after'):
                layer=dict(b['expectedLayers'][0]);assert layer['gainDb']==-12;layer['gainDb']=0
                name=b['name']+'-changed-gain-countermodel';output=root/(name+'.json');args=arguments(pin['path'],b,layer,b['expectedRoute'],output);persist(root/(name+'-argv.json'),args)
                code=invoke(args,root/(name+'.log'));assert code!=0;result=json.loads(output.read_text());assert result['result']=='failed' and result['error_name']=='SceneGraphOracleMismatch'
                negatives.append({'name':name,'exitCode':code,'report':str(output),'scope':'Authored binding rejection, not claimed to reach PCM comparison'})
        assert len(results)==20 and len(negatives)==2
        persist(root/'summary.json',{'status':'passed','positive':results,'negative':negatives,'sourceIntentChecks':sources,'oraclePin':pin,'pcmTolerance':6e-5,'allProcessesReaped':True,'excludedStartupStopAndShutdown':True,'deviceOrAllBoundaryClaim':False})
        persist(report_path.parent/'qualified-report.json',{**report,'independentPcmOracleRun':True,'independentPcmChecks':len(results),'countermodelChecks':len(negatives),'oracleSummary':str(root/'summary.json')})
        print(json.dumps({'status':'passed','positive':len(results),'negative':len(negatives)}))
    except BaseException as e:
        persist(root/'failure.json',{'error':repr(e),'positive':results,'negative':negatives,'sources':sources});raise
if __name__=='__main__':main()
