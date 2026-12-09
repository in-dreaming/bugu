import test from 'node:test';
import assert from 'node:assert/strict';
import path from 'node:path';
import { readFile, readdir, realpath } from 'node:fs/promises';
import { recoverySnapshot as projectRecovery } from '../recovery.ts';
import { canResubmitPending } from '../web/recovery.ts';
const recoverySnapshot = (sessions, operations) => projectRecovery(sessions, operations, 'test-server');
import { startServer } from '../server.ts';
import { sha256 } from '../safety.ts';
import { fixtureDirectory } from './test-helpers.mjs';

const operation = (changes = {}) => ({ id:'op-1',kind:'save-as',status:'failed',phase:'failed',receiptStatus:'persisted',diagnostics:[],...changes });
const publication = (status = 'unknown') => ({status,purpose:'save-as',outputRelativePath:'operations/op-1/saved-project',receiptRelativePath:'operations/op-1/publication.json',registered:false});
const projectSession = {id:'session-1',projectName:'Example',revision:4,draft:{dirty:true},locked:false,source:'/secret/source',projectPath:'/secret/project'};

test('recovery is empty and explicitly limited to the current server', () => {
  assert.deepEqual(recoverySnapshot([],[]), {scope:'current-server',instanceId:'test-server',sessions:[],warnings:[],active:null});
});
test('session recovery exposes pointers and revision, not source or absolute paths', () => {
  assert.deepEqual(recoverySnapshot([projectSession],[]).sessions,[{id:'session-1',projectName:'Example',revision:4,dirty:true,locked:false}]);
});
test('unknown publication remains visible on repeated reads without browser storage', () => {
  const op=operation({publication:publication()});
  const first=recoverySnapshot([], [op]);
  assert.deepEqual(recoverySnapshot([], [op]), first);
  assert.deepEqual(first.warnings[0].reasons,['publication_unknown']);
  assert.equal(first.warnings[0].receiptRelativePath,'operations/op-1/publication.json');
  assert.equal(op.publication.status,'unknown');
});
test('observed publication after failure is not treated as rollback', () => {
  assert.deepEqual(recoverySnapshot([], [operation({publication:publication('observed')})]).warnings[0].reasons,['publication_retained']);
});
test('cancelled private validation still reports retained publication', () => {
  const op=operation({kind:'validate',status:'cancelled',publication:{...publication('observed'),purpose:'private-validation'}});
  assert.deepEqual(recoverySnapshot([], [op]).warnings[0].reasons,['publication_retained']);
});
test('receipt failure is visible even for successful work without publication', () => {
  assert.deepEqual(recoverySnapshot([], [operation({kind:'open',status:'succeeded',receiptStatus:'failed'})]).warnings[0].reasons,['receipt_unconfirmed']);
});
test('custody warning remains terminal and never becomes an active resumable operation', () => {
  const result=recoverySnapshot([], [operation({phase:'custody-unknown',publication:publication(),receiptStatus:'failed'})]);
  assert.equal(result.active,null);
  assert.deepEqual(result.warnings[0].reasons,['custody_unknown','receipt_unconfirmed','publication_unknown']);
});
test('running and finalizing work is only exposed for read-only polling', () => {
  const result=recoverySnapshot([], [operation({status:'running',phase:'saving-receipt',receiptStatus:'pending',publication:publication()})]);
  assert.deepEqual(result.active,{id:'op-1',kind:'save-as',phase:'saving-receipt'});
  assert.deepEqual(result.warnings,[]);
});
test('ordinary success and failure without uncertainty do not invent warnings', () => {
  assert.deepEqual(recoverySnapshot([], [operation(),operation({status:'succeeded',publication:publication('observed')})]).warnings,[]);
});
test('all retained warnings survive later successful operations', () => {
  const ops=Array.from({length:127},(_,i)=>operation({id:`op-${i}`,publication:publication()}));
  ops.push(operation({id:'op-128',status:'succeeded',publication:publication('observed')}));
  assert.equal(recoverySnapshot([],ops).warnings.length,127);
});
test('diagnostic details and mutable operation/session objects never leak', () => {
  const op=operation({publication:publication(),diagnostics:[{details:{path:'/secret/file',token:'secret'}}]});
  const result=recoverySnapshot([projectSession],[op]);
  assert.ok(!JSON.stringify(result).includes('secret'));
  result.warnings[0].reasons.push('custody_unknown'); result.sessions[0].revision=99;
  assert.equal(projectSession.revision,4);
  assert.deepEqual(recoverySnapshot([], [op]).warnings[0].reasons,['publication_unknown']);
});
test('actual recovery route requires launch authentication and does not run tools', async () => {
  const root=await fixtureDirectory('recovery-route');
  const executable=await realpath(process.execPath);
  const pin={path:executable,sha256:sha256(await readFile(executable))};
  const workRoot=path.join(root,'work');
  const live=await startServer({workRoot,executables:{author:pin,preview:pin,runtime:pin},projects:[]});
  try {
    const url=`${live.origin}/api/recovery`;
    assert.equal((await fetch(url)).status,401);
    assert.equal((await fetch(url,{headers:{'X-Bugu-Token':live.token,Origin:'https://wrong.invalid'}})).status,403);
    const response=await fetch(url,{headers:{'X-Bugu-Token':live.token}});
    assert.equal(response.status,200); assert.equal(response.headers.get('cache-control'),'no-store');
    const body=await response.json(); assert.match(body.instanceId,/^[a-f0-9-]{36}$/);
    assert.deepEqual({...body,instanceId:'test-server'},{scope:'current-server',instanceId:'test-server',sessions:[],warnings:[],active:null});
    assert.equal((await (await fetch(url,{headers:{'X-Bugu-Token':live.token}})).json()).instanceId,body.instanceId);
    assert.deepEqual(await readdir(path.join(workRoot,'operations')),[]);
    assert.deepEqual(await readdir(path.join(workRoot,'sessions')),[]);
  } finally { await live.close(); }
});

test('pending request replay is allowed only in its admitting server instance', () => {
  assert.equal(canResubmitPending({serverInstanceId:'launch-a'},'launch-a'),true);
  for (const saved of [{serverInstanceId:'launch-a'},{}, {serverInstanceId:null}, {serverInstanceId:1}]) {
    assert.equal(canResubmitPending(saved,'launch-b'),false);
    assert.equal(canResubmitPending(saved,null),false);
  }
  assert.equal(canResubmitPending({serverInstanceId:''},''),false);
});
