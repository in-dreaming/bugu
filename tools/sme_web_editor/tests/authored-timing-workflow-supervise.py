#!/usr/bin/env python3
"""Bounded outer supervisor for the one two-project HTTP/browser workflow; prepared only."""
import hashlib,json,os,pathlib,signal,subprocess,sys,time
P=pathlib.Path

def need(ok,msg):
    if not ok: raise ValueError(msg)
def pin(p):
    f=P(p['path']);need(f.is_absolute() and f.is_file() and not f.is_symlink(),'regular absolute pin')
    need(hashlib.sha256(f.read_bytes()).hexdigest()==p['sha256'],'pin changed')
def put(p,obj):
    with p.open('w') as f:json.dump(obj,f,indent=2);f.write('\n');f.flush();os.fsync(f.fileno())
def absent(pid):
    try:os.kill(pid,0);return False
    except ProcessLookupError:return True

def main():
    need(os.environ.get('BUGU_AUTHORED_WEB_RUN_APPROVED')=='two-saved-authored-projects','explicit approval')
    need(len(sys.argv)==3,'CONFIG FRESH_SUPERVISOR_ROOT')
    config=P(sys.argv[1]).absolute();original=config.read_bytes();c=json.loads(original);spec=c['supervisor']
    need(spec['deadlineSeconds']==3600,'frozen one-hour overall maximum')
    expected=P(__file__).absolute().with_name('authored-timing-workflow.integration.mjs')
    need(P(spec['workflow']['path'])==expected,'fixed repository workflow')
    for p in [spec['node'],spec['workflow']]:pin(p)
    root=P(sys.argv[2]).absolute();root.mkdir(mode=0o700);work=root/'workflow'
    argv=[spec['node']['path'],'--max-old-space-size=512',str(expected),str(config),str(work)]
    result={'success':False,'primary':None,'cleanupErrors':[],'persistenceErrors':[],'forced':False,'argv':argv,'childGroups':[]}
    child=None
    def reap(pgid):
        if absent(-pgid):return
        result['forced']=True
        for sig in [signal.SIGTERM,signal.SIGKILL]:
            try:os.killpg(pgid,sig)
            except ProcessLookupError:return
            except BaseException as e:result['cleanupErrors'].append(repr(e))
            deadline=time.monotonic()+5
            while time.monotonic()<deadline:
                if absent(-pgid):return
                time.sleep(.025)
        if not absent(-pgid):result['cleanupErrors'].append('remaining process group '+str(pgid))
    def native_groups():
        ledger=work/'NATIVE-PROCESSES.jsonl'
        if not ledger.exists():return []
        groups={};data=ledger.read_bytes().splitlines()
        for index,line in enumerate(data):
            try:r=json.loads(line)
            except Exception:
                result['cleanupErrors'].append('unreadable native ledger row '+str(index));continue
            try:
                need(type(r) is dict, 'ledger object required')
                row=r.get('spawn') or r.get('browserSpawn')
                if row is None:continue
                need(type(row) is dict, 'spawn object required')
                expectedpin=c['browser']['executable'] if row.get('kind')=='browser' else c['executables'].get(row.get('role'))
                need(expectedpin is not None and row['parentPid']==child.pid and row['command']==expectedpin['path'] and row['pin']==expectedpin['sha256'],'native ledger owner/pin mismatch')
                need(type(row['pid']) is int and row['pid']>1 and row['pgid']==row['pid'],'native ledger process group')
                groups[row['pid']]=row
            except BaseException as e:result['cleanupErrors'].append('untrusted ledger row '+str(index)+': '+repr(e))
        return list(groups.values())
    try:
        with (root/'workflow.stdout.log').open('xb') as out,(root/'workflow.stderr.log').open('xb') as err:
            child=subprocess.Popen(argv,stdout=out,stderr=err,start_new_session=True,cwd=expected.parents[3])
            put(root/'spawn.json',{'pid':child.pid,'pgid':child.pid,'argv':argv,'configSha256':hashlib.sha256(original).hexdigest()})
            result['exit']=child.wait(timeout=3600)
            need(result['exit']==0,'workflow failed')
            status=json.loads((work/'RESULT.json').read_bytes());need(status['success'] is True,'inner workflow incomplete')
    except BaseException as e:result['primary']=repr(e)
    finally:
        if child is not None:
            # Stop the wrapper before final ledger collection so it cannot launch another child.
            try:
                if child.poll() is None:reap(child.pid)
                child.wait(timeout=5)
            except BaseException as e:result['cleanupErrors'].append(repr(e))
            try:rows=native_groups()
            except BaseException as e:rows=[];result['cleanupErrors'].append(repr(e))
            for row in rows:
                try:
                    reap(row['pgid']);row={**row,'processAbsent':absent(row['pid']),'groupAbsent':absent(-row['pgid'])};result['childGroups'].append(row)
                    need(row['processAbsent'] and row['groupAbsent'],'child remains')
                except BaseException as e:result['cleanupErrors'].append(repr(e))
            try:
                reap(child.pid);child.wait(timeout=5);result['exit']=child.returncode
                result['wrapperAbsent']=absent(child.pid);result['wrapperGroupAbsent']=absent(-child.pid)
                need(result['wrapperAbsent'] and result['wrapperGroupAbsent'],'wrapper remains')
            except BaseException as e:result['cleanupErrors'].append(repr(e))
        try:
            need(config.read_bytes()==original,'config changed')
            for p in [spec['node'],spec['workflow']]:pin(p)
        except BaseException as e:result['cleanupErrors'].append('post identity: '+repr(e))
        result['success']=result['primary'] is None and not result['forced'] and not result['cleanupErrors'] and result.get('exit')==0
        try:put(root/'RESULT.json',result)
        except BaseException as e:
            result['success']=False;result['persistenceErrors'].append(repr(e))
            try:put(root/'RESULT-PERSISTENCE-FAILURE.json',{**result,'mainResultUntrusted':True})
            except BaseException:pass
    return 0 if result['success'] else 1
if __name__=='__main__':sys.exit(main())
