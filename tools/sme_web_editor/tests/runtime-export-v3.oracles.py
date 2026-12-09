#!/usr/bin/env python3
"""Independent ZIP custody, direct pinned consumer and stable/crossfade PCM proof.
No device listening, all-frame comparison or lossless Opus claim.
"""
import hashlib,json,os,signal,stat,subprocess,sys,zipfile,importlib.util
from pathlib import Path
spec=importlib.util.spec_from_file_location('portable_oracle',Path(__file__).with_name('portable-export-v3.oracles.py'))
base=importlib.util.module_from_spec(spec);spec.loader.exec_module(base)
sha,persist=base.sha,base.persist
FILES={'bank.smebank','scene-policy.json','scene-script.json','preview-provenance.json','manifest.json'}

def invoke(args,log_path,cwd=None):
    with log_path.open('x') as log:
        p=subprocess.Popen(args,stdout=log,stderr=subprocess.STDOUT,start_new_session=True,cwd=cwd)
        try: code=p.wait(timeout=300)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid,signal.SIGTERM)
            try:p.wait(timeout=5)
            except subprocess.TimeoutExpired:os.killpg(p.pid,signal.SIGKILL);p.wait(timeout=5)
            raise
        for target in (p.pid,-p.pid):
            try:os.kill(target,0)
            except ProcessLookupError:pass
            else:raise AssertionError(('process/group survives',target))
        return code,{'pid':p.pid,'exitCode':code,'processAndGroupAbsent':True}

def inspect(input_path):
    i=json.loads(Path(input_path).read_text());root=Path(i['extract']);assert not root.exists()
    archive=Path(i['zip']);assert archive.stat().st_size==i['export']['bytes']<=24*1024*1024
    assert sha(archive)==i['export']['sha256'];content={}
    with zipfile.ZipFile(archive) as z:
        assert z.testzip() is None
        names=z.namelist();assert len(names)==8 and len(set(names))==8
        assert set(names)=={'bundle/','handoff.json','README.txt'}|{'bundle/'+f for f in FILES}
        for e in z.infolist():
            assert not e.flag_bits&1 and e.compress_type==zipfile.ZIP_STORED
            assert not stat.S_ISLNK(e.external_attr>>16) and not (e.external_attr>>16)&0o111
            data=z.read(e.filename);assert len(data)<=24*1024*1024
            for forbidden in i['forbidden']:assert forbidden.encode() not in data,(e.filename,'host path')
            content[e.filename.rstrip('/')]=data
        m=json.loads(content['handoff.json']);assert m['schema']=='bugu.sme.runtime-handoff/v1'
        assert m['inventoryScope']=='all entries except handoff.json'
        inventory={e['path']:e for e in m['inventory']};assert len(inventory)==len(m['inventory'])==7
        assert set(inventory)==set(content)-{'handoff.json'}
        for n,e in inventory.items():
            assert e=={'path':n,'kind':'directory' if n=='bundle' else 'file','bytes':len(content[n]),'sha256':hashlib.sha256(content[n]).hexdigest()}
        b=i['build'];a=i['session']['artifact'];d=i['session']['draft']
        assert m['route']==a['routeAudition']==b['routeAudition']
        assert m['sessionRevision']==i['session']['revision']
        assert m['project']=={'sourceSha256':d['draft_sha256'],'policySha256':d['policy_sha256'],'authoritySha256':d['authority_sha256'],'savedRevision':d['saved_revision'],'documentRevision':d['document_revision'],'generation':d['generation']}
        assert m['tools']=={role:{'sha256':i['pins'][role]['sha256']} for role in ('projectV3','runtimeV3')}
        assert m['bundle']['treeSha256']==i['export']['bundleSha256']==base.tree(Path(b['bundle']))[0]
        assert m['preview']['sha256']==a['sha256'] and m['preview']['bytes']==a['bytes']
        assert m['preview']['renderReportSha256']==sha(Path(b['render'])/'report.json')
        for f in FILES:assert content['bundle/'+f]==(Path(b['bundle'])/f).read_bytes()
        root.mkdir(mode=0o700)
        for n,data in content.items():
            if n=='bundle':(root/n).mkdir(mode=0o700)
            else:
                (root/n).parent.mkdir(exist_ok=True)
                with (root/n).open('xb') as out:out.write(data)
    # Genuine existing native consumer runs from the new extraction root, with no source-project argument.
    runtime=i['pins']['runtimeV3'];assert sha(runtime['path'])==runtime['sha256']
    render=root/'fresh-render';args=[runtime['path'],'--bundle',str(root/'bundle'),'--output-dir',str(render)]
    persist(root/'consumer-command.json',args);code,process=invoke(args,root/'consumer.log',root);assert code==0
    assert sha(render/'report.json')==sha(Path(b['render'])/'report.json')
    report=json.loads((render/'report.json').read_text());assert report['result']=='passed'
    for k in ['worker_joined','session_closed','provider_destroyed','shutdown_resources_observed','host_completion_observation_complete']:assert report[k] is True,k
    for k in ['shutdown_sample_leases','shutdown_live_instances','provider_live','host_completion_dropped']:assert report[k]==0,k
    assert sha(render/'output.wav')==a['sha256']==report['output_sha256']
    replay=dict(b,name=b['name']+'-extracted',bundle=str(root/'bundle'),render=str(render),wavSha256=sha(render/'output.wav'))
    persist(root/'replay-build.json',replay)
    persist(root/'inspection.json',{'status':'passed','exactFiveNativeFiles':True,'zipEntries':8,'regularFiles':7,'noSourceHistoryExecutablesOrRawLogs':True,'hostPathsAndCredentialsExcluded':True,'independentZipfileCrcCheck':True,'bundleByteIdentity':True,'freshConsumer':process,'byteIdenticalReplayWav':True,'byteIdenticalRuntimeReport':True,'manifest':m})
    print('PASS independent ZIP extraction and genuine pinned runtime consumer',flush=True)

def main():
    if len(sys.argv)==3 and sys.argv[1]=='inspect':return inspect(sys.argv[2])
    assert len(sys.argv)==4,'REPORT ORACLE_ELF ORACLE_SHA256'
    report_path,oracle=map(Path,sys.argv[1:3]);expected=sys.argv[3]
    assert oracle.read_bytes()[:4]==b'\x7fELF' and sha(oracle)==expected
    report=json.loads(report_path.read_text());intentions=json.loads((report_path.parent/'test-intentions.json').read_text());assert report['status']=='passed'
    assert [b['name'] for b in report['builds']]==intentions['buildNames']
    root=report_path.parent/'independent-oracles';root.mkdir(mode=0o700);results=[];negatives=[]
    try:
        for b in report['builds']:
            mode=b['mode'];assert b['intendedStateIds']==intentions['routes'][mode]
            assert json.loads(Path(b['expectedRoute']).read_text())==intentions['routes'][mode]
            assert b['expectedLayers']==intentions['layers'] and b['expectedStateTrackCounts']==intentions['counts']
            assert b.get('expectedExitTicks')==(intentions['cueTicks'] if b['name'].startswith('cue-') else None)
            exported=next(e for e in report['exports'] if e['name']==b['name']);assert json.loads(Path(exported['inspection']).read_text())['status']=='passed'
            replay=json.loads((Path(exported['extract'])/'replay-build.json').read_text())
            for candidate in (b,replay):
                name=candidate['name'];layer=next(l for l in intentions['layers'] if l['id']=='layer-1-bass');output=root/(name+'.json')
                args=base.arguments(oracle,candidate,layer,candidate['expectedRoute'],output);persist(root/(name+'-command.json'),args)
                code,proc=invoke(args,root/(name+'.log'));assert code==0,(name,code)
                e=json.loads(output.read_text());metrics=base.verify(e,candidate);results.append({'name':name,'report':str(output),'reportSha256':sha(output),'metrics':metrics,'process':proc})
                persist(root/'progress.json',{'results':results,'negatives':negatives});print('PASS independent PCM '+name,flush=True)
            if b['name']=='ordinary-custom':
                for kind in ('route','count'):
                    wrong=dict(replay);route=Path(b['expectedRoute'])
                    if kind=='route':
                        route=root/'wrong-route.json';persist(route,['explore','tension','combat','dialogue'])
                    else:wrong['expectedStateTrackCounts']=[4,4,4,4]
                    name='negative-'+kind;out=root/(name+'.json');args=base.arguments(oracle,wrong,layer,route,out);persist(root/(name+'-command.json'),args)
                    code,proc=invoke(args,root/(name+'.log'));assert code!=0
                    result=json.loads(out.read_text());assert result['result']=='failed'
                    negatives.append({'name':name,'error':result['error_name'],'report':str(out),'process':proc})
        assert len(results)==8 and len(negatives)==2
        assert sha(oracle)==expected
        summary={'status':'passed','independentPcmChecks':8,'negativeChecks':2,'oracleSha256':expected,'results':results,'negatives':negatives,'allBoundaryPcmClaimed':False,'deviceAudioOrListeningClaimed':False,'sourceOriginalPcmLosslessEqualityClaimed':False}
        persist(root/'summary.json',summary);persist(report_path.parent/'qualified-report.json',dict(report,independentPcmOracleRun=True,independentPcmChecks=8,independentOracleSummary=str(root/'summary.json')))
    except BaseException as error:
        persist(root/'failure.json',{'error':repr(error),'results':results,'negatives':negatives});raise
if __name__=='__main__':main()
