#!/usr/bin/env python3
"""Prepared, gated two saved-project reference/oracle pairs. Never runs a publisher/runtime."""
import hashlib, importlib.util, json, os, pathlib, signal, subprocess, sys, time
P = pathlib.Path

def need(ok, reason):
    if not ok: raise ValueError(reason)

def digest(data): return hashlib.sha256(data).hexdigest()
def regular(p):
    p = P(p)
    need(p.is_absolute() and p.is_file() and not p.is_symlink(), 'absolute regular file required')
    return p.read_bytes()
def pinned(pin):
    data = regular(pin['path']); need(digest(data) == pin['sha256'], 'input/tool pin changed: ' + pin['path']); return data

def put(p, obj):
    with p.open('w', encoding='utf8') as f:
        json.dump(obj, f, indent=2); f.write('\n'); f.flush(); os.fsync(f.fileno())

def tree(root):
    root = P(root); need(root.is_absolute() and root.is_dir() and not root.is_symlink(), 'absolute directory')
    out = {}
    for p in sorted(root.rglob('*')):
        need(not p.is_symlink(), 'symlink input rejected')
        if p.is_file(): out[str(p.relative_to(root))] = digest(p.read_bytes())
        else: need(p.is_dir(), 'special input rejected')
    return out

def absent(pid):
    try: os.kill(pid, 0); return False
    except ProcessLookupError: return True

def main():
    need(os.environ.get('BUGU_AUTHORED_WEB_PCM_APPROVED') == 'two-reference-two-oracle-no-retry', 'explicit execution gate')
    need(len(sys.argv) == 3, 'CONFIG FRESH_ROOT')
    config_path=P(sys.argv[1]).absolute(); config_data = regular(config_path); c = json.loads(config_data)
    root = P(sys.argv[2]).absolute(); root.mkdir(mode=0o700)
    report = {'success': False, 'primary': None, 'cleanupErrors': [], 'persistenceErrors': [], 'runs': [], 'completedCases': 0,
              'maximumCalls': {'reference': 2, 'oracle': 2}, 'publisherCalls': 0, 'runtimeCalls': 0, 'retries': 0}
    snapshots = []; generated = []; pins = [c['reference'], c['python'], c['oracle'], c['timingHelper'], *c['helperFiles'], c['cases'], c['httpResult']]
    def verify():
        need(regular(config_path)==config_data, 'config bytes changed')
        for pin in [*pins, *generated]: pinned(pin)
        for item in snapshots: need(tree(item['path']) == item['files'], 'input tree changed: ' + item['path'])
    def save_runs(): put(root/'processes.json', report['runs'])
    def cleanup(child, row):
        # Each stage is best effort; a failed persistence/signal never skips join.
        try: alive = child.poll() is None or not absent(-child.pid)
        except Exception as e: alive = True; report['cleanupErrors'].append(repr(e))
        if alive:
            row['forced'] = True
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try: os.killpg(child.pid, sig)
                except ProcessLookupError: pass
                except Exception as e: report['cleanupErrors'].append(repr(e))
                try: child.wait(timeout=5)
                except subprocess.TimeoutExpired: pass
                except Exception as e: report['cleanupErrors'].append(repr(e))
                end = time.monotonic()+5
                try:
                    while not absent(-child.pid) and time.monotonic()<end: time.sleep(.025)
                    if child.poll() is not None and absent(-child.pid): break
                except Exception as e: report['cleanupErrors'].append(repr(e))
        try: child.wait(timeout=5)
        except Exception as e: report['cleanupErrors'].append(repr(e))
        row['exit'] = child.returncode
        for key, pid in [('processAbsent', child.pid), ('groupAbsent', -child.pid)]:
            try: row[key] = absent(pid)
            except Exception as e: row[key] = False; report['cleanupErrors'].append(repr(e))
    def run(role, args, work):
        need(len(report['runs']) < 4 and sum(r['role']==role for r in report['runs']) < 2, 'four-call budget')
        verify()
        argv = ([c['python']['path'], '-B', c['oracle']['path']] if role=='oracle' else [c['reference']['path']])+list(map(str,args))
        row = {'role':role, 'argv':argv, 'cwd':str(work), 'deadlineSeconds':300, 'forced':False}; report['runs'].append(row); save_runs()
        child = None; primary = None
        try:
            with (work/(role+'.stdout.log')).open('xb') as out, (work/(role+'.stderr.log')).open('xb') as err:
                child = subprocess.Popen(argv, cwd=work, stdout=out, stderr=err, start_new_session=True,
                                         env={**os.environ, 'PYTHONDONTWRITEBYTECODE':'1'})
                # start_new_session means pid==pgid, avoiding getpgid quick-exit races.
                row.update(pid=child.pid, pgid=child.pid); save_runs()
                child.wait(timeout=300)
        except BaseException as e: primary=e; row['primary']=repr(e)
        finally:
            if child is not None: cleanup(child,row)
            try: save_runs()
            except Exception as e: report['persistenceErrors'].append(repr(e))
        if primary: raise primary
        need(row.get('exit')==0 and not row['forced'] and row.get('processAbsent') and row.get('groupAbsent') and not report['cleanupErrors'] and not report['persistenceErrors'], 'child or cleanup failure')
        verify()
    try:
        verify(); need(len(c['routes'])==2, 'two explicit routes'); need(pinned(c['reference']).startswith(b'\x7fELF'), 'reference ELF')
        debug=P(c['oracle']['path']).parent
        need(P(c['oracle']['path']).name=='authored_scene_pcm_oracle_v1.py', 'unchanged independent oracle entry')
        need(P(c['timingHelper']['path'])==debug/'authored_timing_reference_v1.py', 'same pinned timing dependency')
        need({P(p['path']) for p in c['helperFiles']}=={debug/'authored_scene_evidence_v1.py',debug/'authored_scene_pcm_model_v1.py'} and len(c['helperFiles'])==2, 'complete direct oracle dependency pins')
        cases=json.loads(pinned(c['cases'])); status=json.loads(pinned(c['httpResult']))
        need(status['success'] is True and status['completedCases']==2 and len(cases)==2, 'successful exact HTTP prerequisite')
        need(status['nativeCounts']=={'authoredSceneProjectV1':36,'authoredScenePublisherV1':2,'authoredSceneRuntimeV1':2}, 'HTTP budget proof')
        need(P(c['cases']['path']).parent==P(c['httpResult']['path']).parent, 'same HTTP evidence root')
        spec=importlib.util.spec_from_file_location('frozen_authored_timing',c['timingHelper']['path']); helper=importlib.util.module_from_spec(spec)
        sys.dont_write_bytecode=True; spec.loader.exec_module(helper)
        for case in cases:
            for field in ['sourceProject','bundle','render']: snapshots.append({'path':case[field],'files':tree(case[field])})
        put(root/'intent.json', {'configSha256':digest(config_data),'config':c,'inputs':snapshots,'qualification':'two actual saved compositions; not an on/off pair'})
        for i,case in enumerate(cases):
            need(case['index']==i and case['originalUnchanged'] and case['media17Unchanged'], 'case identity')
            work=root/('case-'+str(i)); work.mkdir(); raw=P(case['sourceProject']); bundle=P(case['bundle']); render=P(case['render'])
            source=(raw/'project.toml').read_bytes(); artifact=case['build']['artifact']; proof=artifact['authoredTiming']
            need(source==(bundle/'project.toml').read_bytes() and digest(source)==proof['projectSha256'], 'actual saved source')
            for key,name in [('policySha256','authored-policy.json'),('bankSha256','bank.smebank'),('timingSha256','timing.json'),('sourceProvenanceSha256','source-provenance.json'),('overlaySha256','overlay.json'),('audioSha256','overlay.wav'),('sidechainSha256','sidechain.json')]:
                need(digest((bundle/name).read_bytes())==proof[key], 'artifact input binding: '+key)
            need((raw/'author-spec.json').read_bytes()==(bundle/'authored-policy.json').read_bytes(), 'saved policy')
            need(digest((render/'output.wav').read_bytes())==artifact['sha256'], 'actual Build WAV')
            timing=helper.AuthoredTiming(source); expected=work/'expected-timing.json'; put(expected,timing.expectation())
            # Frozen route is configured as names, independently matched to authored source and exact script.
            route=c['routes'][i]; need(len(route)==3 and route[0]==route[2] and route[0]!=route[1], 'A-B-A route')
            states={r['id'] for r in timing.source['states']}; need(all(n in states for n in route), 'route source identities')
            rows=[]
            for j,(action,at,deadline) in enumerate([('start',0,16384),('state',163840,399872),('state',400128,700160),('stop',700416,708608)]):
                rows.append({'action_id':j+1,'action':action,'state_id':helper.stable_id(route[j]) if j<3 else None,'at_frame':at,'deadline_frame':deadline})
            need(json.loads((bundle/'scene-script.json').read_bytes())=={'schema':'bugu.sme.scene-graph-script/v1','actions':rows}, 'unchanged explicit script')
            route_path=work/'expected-route.json'; put(route_path,route)
            for p in [expected, route_path]: generated.append({'path':str(p),'sha256':digest(p.read_bytes())})
            definitions=[json.loads(x['value']) for x in timing.source['author_metadata'] if x['id']=='bugu.fixed-sidechain.v1']; need(len(definitions)==1,'one source sidechain')
            dsp=definitions[0]; need(json.loads((bundle/'sidechain.json').read_bytes())==dsp,'source sidechain binding')
            need(type(dsp['sidechain_enabled']) is bool and type(dsp['music_gain_db']) is int and -60<=dsp['music_gain_db']<=0,'fixed DSP fields')
            reference=work/'reference'; oracle=work/'oracle.json'
            run('reference',['--bank',bundle/'bank.smebank','--expected-timing',expected,'--output-dir',reference],work)
            snapshots.append({'path':str(reference),'files':tree(reference)})
            run('oracle',['--bundle',bundle,'--project',raw,'--render',render,'--reference',reference,'--expected-timing',expected,'--expected-route',route_path,'--expect-enabled',str(dsp['sidechain_enabled']).lower(),'--expect-gain-db',dsp['music_gain_db'],'--report',oracle],work)
            oracle_bytes=oracle.read_bytes(); result=json.loads(oracle_bytes); need(result['result']=='passed','full unchanged oracle failed')
            generated.append({'path':str(oracle),'sha256':digest(oracle_bytes)})
            report.setdefault('oracleReports',[]).append({'path':str(oracle),'sha256':digest(oracle_bytes)})
            report['completedCases']+=1
        need(len(report['runs'])==4, 'exact four calls'); verify()
    except BaseException as e: report['primary']=repr(e)
    finally:
        try: verify()
        except Exception as e: report['cleanupErrors'].append('post-input-check: '+repr(e))
        report['success']=report['primary'] is None and not report['cleanupErrors'] and not report['persistenceErrors'] and report['completedCases']==2
        try: put(root/'RESULT.json',report)
        except Exception as e:
            report['persistenceErrors'].append(repr(e)); report['success']=False
            try: put(root/'RESULT-PERSISTENCE-FAILURE.json',{**report,'mainResultUntrusted':True})
            except Exception: pass
    return 0 if report['success'] else 1

if __name__=='__main__': sys.exit(main())
