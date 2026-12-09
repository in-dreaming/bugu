import assert from 'node:assert/strict';
import test from 'node:test';
import { AdmissionGate, assertCurrentArtifact } from '../operation_guard.ts';
import { LIMITS } from '../contracts.ts';
import { apiError } from './test-helpers.mjs';

function admission(overrides = {}) {
  return { requestId: 'request-1', fingerprint: 'same-route-and-body', operationId: 'operation-1', expectedRevision: 4, actualRevision: 4, ...overrides };
}

test('a mutation reserves its owner before returning and exact retry reuses the receipt', () => {
  const gate = new AdmissionGate();
  assert.deepEqual(gate.reserve(admission()), { operationId: 'operation-1', duplicate: false });
  assert.equal(gate.active, 'operation-1');
  assert.deepEqual(gate.reserve(admission({ operationId: 'must-not-start' })), { operationId: 'operation-1', duplicate: true });
  assert.equal(gate.active, 'operation-1');
});

test('simultaneous identical admission has one job owner, not two asynchronous launches', async () => {
  const gate = new AdmissionGate();
  let jobsStarted = 0;
  let finish;
  const pending = new Promise(resolve => { finish = resolve; });
  async function attempt(operationId) {
    const result = gate.reserve(admission({ operationId }));
    if (!result.duplicate) { jobsStarted++; await pending; }
    return result;
  }
  const first = attempt('operation-1');
  const second = attempt('must-not-start');
  assert.equal(jobsStarted, 1);
  assert.equal(gate.active, 'operation-1');
  finish();
  const results = await Promise.all([first, second]);
  assert.deepEqual(results.map(result => result.operationId), ['operation-1', 'operation-1']);
  assert.deepEqual(results.map(result => result.duplicate), [false, true]);
  gate.release('operation-1');
});

test('idempotency persists after completion and changed-content reuse conflicts', () => {
  const gate = new AdmissionGate();
  gate.reserve(admission());
  assert.throws(() => gate.reserve(admission({ fingerprint: 'different-body' })), apiError('request_id_conflict', 409));
  gate.release('operation-1');
  assert.equal(gate.active, null);
  assert.deepEqual(gate.reserve(admission({ operationId: 'must-not-start', actualRevision: 5 })), { operationId: 'operation-1', duplicate: true });
  assert.equal(gate.active, null);
  assert.throws(() => gate.reserve(admission({ fingerprint: 'different-route' })), apiError('request_id_conflict', 409));
});

test('stale or malformed revisions fail without reserving a request or job', () => {
  const gate = new AdmissionGate();
  assert.throws(() => gate.reserve(admission({ expectedRevision: 3 })), apiError('stale_revision', 409));
  assert.equal(gate.active, null);
  assert.equal(gate.existing('request-1', 'same-route-and-body'), null);
  for (const expectedRevision of [undefined, 0, -1, '4', false, 1.5, NaN, Number.MAX_SAFE_INTEGER + 1]) {
    assert.throws(() => gate.reserve(admission({ expectedRevision })), apiError('invalid_revision'));
    assert.equal(gate.active, null);
  }
  assert.equal(gate.reserve(admission()).duplicate, false);
});

test('a different mutation stays blocked until its active owner releases', () => {
  const gate = new AdmissionGate();
  gate.reserve(admission());
  const next = admission({ requestId: 'request-2', operationId: 'operation-2' });
  assert.throws(() => gate.reserve(next), apiError('operation_busy', 409));
  assert.equal(gate.existing('request-2', next.fingerprint), null);
  assert.equal(gate.active, 'operation-1');
  gate.release('operation-1');
  assert.deepEqual(gate.reserve(next), { operationId: 'operation-2', duplicate: false });
});

test('only the current owner can release admission', () => {
  const gate = new AdmissionGate();
  gate.reserve(admission());
  assert.throws(() => gate.release('unrelated-operation'), apiError('operation_owner', 500));
  assert.equal(gate.active, 'operation-1');
  gate.release('operation-1');
  assert.throws(() => gate.release('operation-1'), apiError('operation_owner', 500));
});

test('unknown custody retains the lock and cannot be cleared by a later release', () => {
  const gate = new AdmissionGate();
  gate.reserve(admission());
  gate.release('operation-1', true);
  assert.equal(gate.active, 'operation-1');
  assert.equal(gate.poisoned, true);
  gate.release('operation-1', false);
  assert.equal(gate.active, 'operation-1');
  assert.equal(gate.poisoned, true);
  assert.throws(() => gate.reserve(admission({ requestId: 'request-2', operationId: 'operation-2' })), apiError('custody_unknown', 503));
  assert.deepEqual(gate.reserve(admission()), { operationId: 'operation-1', duplicate: true });
});

test('operation history is bounded without evicting old idempotency records', () => {
  const gate = new AdmissionGate();
  for (let index = 0; index < LIMITS.operations; index++) {
    const operationId = `operation-${index}`;
    assert.equal(gate.reserve(admission({ requestId: `request-${index}`, operationId })).duplicate, false);
    gate.release(operationId);
  }
  assert.throws(() => gate.reserve(admission({ requestId: 'overflow', operationId: 'overflow-operation' })), apiError('operation_limit', 409));
  assert.equal(gate.active, null);
  assert.deepEqual(gate.reserve(admission({ requestId: 'request-0', operationId: 'must-not-start' })), { operationId: 'operation-0', duplicate: true });
});

test('invalid request IDs never acquire admission', () => {
  const gate = new AdmissionGate();
  for (const requestId of ['', '../request', 'x'.repeat(65), null]) {
    assert.throws(() => gate.reserve(admission({ requestId })), apiError('invalid_id'));
    assert.equal(gate.active, null);
  }
});

function artifactState() {
  const artifact = { id: 'artifact-1', url: '/api/artifacts/artifact-1', sha256: 'a'.repeat(64), bytes: 128, revision: 4, mediaType: 'audio/wav' };
  return { artifact, session: { revision: 4, artifact, draft: { dirty: false } }, operation: { status: 'succeeded' } };
}

test('only a successful artifact for the current clean revision can be served', () => {
  const current = artifactState();
  assert.doesNotThrow(() => assertCurrentArtifact(current.artifact, current.session, current.operation));
  for (const status of ['running', 'failed', 'cancelled']) {
    assert.throws(() => assertCurrentArtifact(current.artifact, current.session, { status }), apiError('stale_artifact', 409));
  }
  assert.throws(() => assertCurrentArtifact(current.artifact, current.session, undefined), apiError('stale_artifact', 409));
});

test('edits, new revisions and replaced or cleared artifacts make old output stale', () => {
  for (const change of [{ revision: 5 }, { draft: { dirty: true } }, { artifact: null }, { artifact: { id: 'artifact-2' } }]) {
    const current = artifactState();
    assert.throws(() => assertCurrentArtifact(current.artifact, { ...current.session, ...change }, current.operation), apiError('stale_artifact', 409));
  }
  // Undoing to identical bytes still cannot revive an earlier revision's URL.
  const current = artifactState();
  assert.throws(() => assertCurrentArtifact(current.artifact, { ...current.session, revision: 6, draft: { dirty: false } }, current.operation), apiError('stale_artifact', 409));
});
