import test from 'node:test';
import assert from 'node:assert/strict';
import {windowsAbsolute,windowsOrdinaryArgv,WindowsRunnerContext,windowsPublicationUnknown} from '../windows_runner.ts';
import {classifyWindowsTerminal} from '../windows_supervisor.mjs';
const root='D:\\工作区\\run',dir=root+'\\op';
const ctx={workRoot:root,inputRoots:['D:\\registered']};
const project='D:\\registered\\graph',plan='D:\\registered\\plan.json',output=dir+'\\bundle';
test('Windows canonical drive-rooted paths preserve Chinese and spaces, reject aliases',()=>{
 assert.equal(windowsAbsolute('D:\\工作区\\space dir\\file.wav'),'D:\\工作区\\space dir\\file.wav');
 for(const bad of ['D:relative','\\\\server\\share\\file','\\\\?\\D:\\file','D:\\a\\..\\b','D:\\a\\.\\b','D:/a/b','D:\\a:stream','D:\\a\\CON.txt','D:\\a\\COM1','D:\\a\\b.','D:\\a\\ b','D:\\a\\b ','D:\\a\\','D:\\a\\b\u0000','D:\\a\\\\b'])
  assert.throws(()=>windowsAbsolute(bad),e=>e.code==='unsafe_path',bad);
});
test('ordinary native read/apply and preview do not receive write opt-in',()=>{
 for(const op of ['read','apply','preview']){
  const args=['--operation',op,'--project',project,...(op==='read'?[]:['--plan',plan])];
  assert.deepEqual(windowsOrdinaryArgv(ctx,'projectV3',args,dir),{args,publishes:false,operation:op});
 }
});
test('ordinary write and runtime opt-in is owned by trusted adapter',()=>{
 for(const op of ['init','save','build']){
  const args=['--operation',op,'--project',project,...(op==='init'?['--policy','explicit-policy.json']:['--plan',plan]),'--output-dir',output];
  assert.deepEqual(windowsOrdinaryArgv(ctx,'projectV3',args,dir),{args:[...args,'--windows-private-output','v1'],publishes:true,operation:op});
 }
 const args=['--bundle',output,'--output-dir',dir+'\\render'];
 assert.deepEqual(windowsOrdinaryArgv(ctx,'runtimeV3',args,dir),{args:[...args,'--windows-private-output','v1'],publishes:true,operation:'runtime'});
});
test('fault and nonordinary role actions, user opt-in and duplicates denied',()=>{
 const args=['--operation','read','--project',project];
 for(const more of [['--test-publication-fault','reserve'],['--windows-private-output','v1'],['--project',project],['--hold-loop-boundary','true']])
  assert.throws(()=>windowsOrdinaryArgv(ctx,'projectV3',[...args,...more],dir));
 for(const op of ['provision-private-root','runtime','media-update','stinger-checkpoint'])
  assert.throws(()=>windowsOrdinaryArgv(ctx,'projectV3',['--operation',op,'--project',project],dir));
});
test('native input/plan confinement and fresh direct output shape',()=>{
 const build=(p,pl,out)=>['--operation','build','--project',p,'--plan',pl,'--output-dir',out];
 for(const [p,pl,out] of [['D:\\other',plan,output],[project,'D:\\unregistered\\plan.json',output],[project,plan,root+'\\escape'],[project,plan,dir+'\\nested\\escape'],[dir,plan,output],[project,plan,project+'\\output']])
  assert.throws(()=>windowsOrdinaryArgv(ctx,'projectV3',build(p,pl,out),dir));
 assert.throws(()=>windowsOrdinaryArgv(ctx,'runtimeV3',['--bundle',project,'--output-dir',output],dir));
});
test('private rejection receipt requires no child, no logs, exact confirmed terminal',()=>{
 const terminal=JSON.stringify({schema:'bugu.sme.windows-supervisor/v1',status:'rejected',reason:'workspace_rejected',pid:0,exitCode:0,active:0,stdoutBytes:0,stderrBytes:0});
 const args={terminal,supervisorExit:0,signal:null,stderr:'',stdoutLength:0,stderrLength:0,cap:1024,allowPrivateRejection:true,logsAbsent:true};
 assert.deepEqual(classifyWindowsTerminal(args),{status:'rejected',reason:'workspace_rejected',exitCode:null,custodyUnknown:false,publishEligible:false});
 for(const changed of [{logsAbsent:false},{allowPrivateRejection:false},{supervisorExit:2},{terminal:terminal.replace('"pid":0','"pid":1')},{terminal:terminal.replace('workspace_rejected','invented')},{stdoutLength:1}])
  assert.equal(classifyWindowsTerminal({...args,...changed}).status,'unknown');
});
test('actual process completion cannot imply successful filesystem publication',()=>{
 assert.equal(windowsPublicationUnknown('graph-project-v3: published=unknown windows_terminal=unknown'),true);
 assert.equal(windowsPublicationUnknown('windows_runtime=passed windows_custody=closed windows_publication=unknown'),true);
 assert.equal(windowsPublicationUnknown('windows_runtime=failed windows_custody=none windows_publication=published'),false);
 assert.equal(windowsPublicationUnknown('windows_terminal=rejected published=false'),false);
});
test('native context cannot be instantiated by an untrusted caller or non-Windows platform',async()=>{
 assert.throws(()=>new WindowsRunnerContext(Symbol(),{},'',{},{},{},[]),e=>e.code==='unsupported_platform');
 if(process.platform!=='win32')await assert.rejects(WindowsRunnerContext.create({}),e=>e.code==='unsupported_platform');
});
