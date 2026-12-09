// Production UI functions and HTTP envelopes in a DOM-intent harness.
// This is not browser layout, native WAV-quality, or playback evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { createHash, webcrypto } from 'node:crypto';
import { LivePlayer } from '../web/live.ts';
import { canResubmitPending } from '../web/recovery.ts';
import { parseStemUpload } from '../stem_upload.ts';

const html = await readFile(new URL('../web/index.html', import.meta.url), 'utf8');
class Element {
  constructor(tag = 'div') {
    this.tag = tag; this.children = []; this.hidden = false; this.disabled = false;
    this._value = null; this.open = false; this.showCount = 0; this.dataset = {};
    this.events = new Map(); this.classList = { add() {}, remove() {}, toggle() {} };
    this.style = { setProperty() {} }; this.attributes = new Map(); this.files = [];
  }
  get value() { return this._value ?? (this.tag === 'select' ? this.children[0]?.value ?? '' : ''); }
  set value(value) {
    this._value = this.tag === 'select' && !this.children.some(option => option.value === value) ? '' : value;
    if (this.type === 'file' && value === '') this.files = [];
  }
  get options() { return this.children; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; this._value = null; }
  addEventListener(type, handler, options = {}) {
    const list = this.events.get(type) ?? [];
    list.push({ handler, once: options.once }); this.events.set(type, list);
  }
  emit(type, extra = {}) {
    const event = { type, target: this, preventDefault() {}, ...extra };
    for (const listener of [...(this.events.get(type) ?? [])]) {
      if (listener.once) this.events.set(type, this.events.get(type).filter(value => value !== listener));
      listener.handler(event);
    }
  }
  dispatchEvent(event) { this.emit(event.type, event); return true; }
  querySelectorAll(selector) {
    return this.children.flatMap(child => [...(selector.split(',').includes(child.tag) ? [child] : []), ...child.querySelectorAll(selector)]);
  }
  setAttribute(name, value) { this.attributes.set(name, value); }
  removeAttribute(name) { this.attributes.delete(name); if (name === 'src') this.src = ''; }
  getAttribute(name) { return name === 'src' ? this.src || null : this.attributes.get(name) ?? null; }
  setCustomValidity(message) { this.validationMessage = message; }
  click() { this.emit('click'); }
  reportValidity() {} pause() {} load() {} focus() { this.focused = true; } select() {}
  showModal() { assert.equal(this.open, false, 'dialog cannot be opened twice'); this.open = true; this.showCount++; }
  close(value) {
    if (value !== undefined) this.returnValue = value;
    if (!this.open) return;
    this.open = false; this.emit('close');
  }
  escape() { this.emit('cancel'); this.close(); }
}
class Option extends Element {
  constructor(text, value) { super('option'); this.textContent = text; this.value = value; }
}
const strip = source => stripTypeScriptTypes(source, { mode: 'strip' }).replace(/^import .*;\s*$/gm, '').replace(/^export /gm, '');
const preparationSource = strip(await readFile(new URL('../web/wav_preparation.ts', import.meta.url), 'utf8'));
const source = `(function () { ${preparationSource}\nglobalThis.mountWavPreparation = mountWavPreparation; })();\n` + strip(await readFile(new URL('../web/route_audition.ts', import.meta.url), 'utf8')) + '\n' +
  strip(await readFile(new URL('../web/app.ts', import.meta.url), 'utf8')).replace('void initialize();', `globalThis.app = {
    initialize, setSession, render, showStemCreation, createFromStems, submitPending, cancelOperation,
    getPending: () => pending, getSession: () => session, getLogs: () => logs,
    busy: value => { loading = value; render(); },
    forgetRecovery: () => { recovery = null; recoveryUnavailable = true; }
  };`);
const ok = value => ({ ok: true, json: async () => value });
const rejected = (status = 503, code = 'unavailable') => ({ ok: false, status, json: async () => ({ error: { code, message: 'Rejected by service.' } }) });
const settle = () => new Promise(resolve => setTimeout(resolve, 0));
function deferred() { let resolve; const promise = new Promise(done => { resolve = done; }); return { promise, resolve }; }
async function until(predicate) {
  for (let i = 0; i < 1000; i++) { if (predicate()) return; await settle(); }
  assert.fail('Production UI did not reach the expected state.');
}
function session(overrides = {}) {
  return {
    id: 'original', projectId: 'original-project', projectName: 'Original', revision: 1, actionCount: 0,
    generation: 0, locked: false, saved: true, artifact: null, validation: { status: 'not_run' },
    draft: {
      schema: 'bugu.sme.web-draft/v3', dirty: false, document_revision: 1,
      draft_sha256: 'a'.repeat(64), base_project_sha256: 'b'.repeat(64), policy_sha256: 'c'.repeat(64),
      states: [], edges: [], initial_state: '', route: { state_ids: [], edge_ids: [] },
    }, ...overrides,
  };
}
async function harness({ capabilities = {}, stored = [], instanceId = 'launch' } = {}) {
  const elements = new Map();
  for (const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g)) {
    const element = new Element(match[1]);
    element.type = /type="([^"]+)"/.exec(match[0])?.[1];
    element.value = /value="([^"]*)"/.exec(match[0])?.[1] ?? '';
    elements.set(match[2], element);
  }
  for (const match of html.matchAll(/<select\b[^>]*id="([^"]+)"[^>]*>([\s\S]*?)<\/select>/g)) {
    const element = elements.get(match[1]); element.replaceChildren();
    for (const item of match[2].matchAll(/<option value="([^"]*)"([^>]*)>([^<]*)<\/option>/g)) {
      const option = new Option(item[3], item[1]); option.disabled = item[2].includes('disabled'); element.append(option);
      if (item[2].includes('selected')) element.value = item[1];
    }
  }
  const requests = [], values = new Map(stored), windowEvents = new Element();
  let id = 0, fetchOther = async () => rejected();
  let recoveryRead = async () => ok({ scope: 'current-server', instanceId, sessions: [], warnings: [], active: null });
  const bootstrap = { projects: [], recipes: [], capabilities: {
    explicitGraphV3: true, graphBuildV3: true, stemProjectCreateV3: true, stemProjectPreflightV1: true, maxActions: 15, maxGenerations: 8, ...capabilities,
  }, limits: {} };
  const context = vm.createContext({
    mountMediaCatalog: () => ({ update() {}, destroy() {}, stopPlayback() {} }), mountSourceWaveform: () => ({ update() {}, destroy() {} }), mountGraphCanvas: () => ({ update() {}, destroy() {} }),
    LivePlayer, canResubmitPending, Event, console, URLSearchParams, URL, Blob, AbortController, TextEncoder, TextDecoder,
    crypto: { randomUUID: () => `request-${++id}`, subtle: webcrypto.subtle }, setTimeout,
    document: { getElementById: id => elements.get(id), createElement: tag => new Element(tag),
      createTextNode: text => Object.assign(new Element(), { textContent: text }), addEventListener() {} },
    Option, window: { location: { hash: '#token=test', pathname: '/', search: '' }, addEventListener: (...args) => windowEvents.addEventListener(...args), setTimeout },
    history: { state: null, replaceState() {} },
    sessionStorage: { getItem: key => values.get(key) ?? null, setItem: (key, value) => values.set(key, value), removeItem: key => values.delete(key) },
    fetch: async (url, options) => {
      requests.push({ url, options });
      if (url === '/api/bootstrap') return ok(bootstrap);
      if (url === '/api/recovery') return recoveryRead();
      return fetchOther(url, options);
    },
  });
  vm.runInContext(source, context); await context.app.initialize();
  return {
    app: context.app, bootstrap, values, requests,
    element: id => elements.get(id), click: id => elements.get(id).emit('click'),
    input(id, value) { elements.get(id).value = value; elements.get(id).emit(id === 'stem-profile' ? 'change' : 'input'); },
    file(id, file) { elements.get(id).files = file ? [file] : []; elements.get(id).emit('change'); },
    emitWindow: (...args) => windowEvents.emit(...args),
    check: () => context.app.createFromStems('check-stems'),
    submit: () => context.app.createFromStems(), submitEvent: () => elements.get('stem-create-form').emit('submit'),
    posts: () => requests.filter(request => request.options?.method === 'POST'),
    fetchWith: fn => { fetchOther = fn; }, recoveryWith: fn => { recoveryRead = fn; },
  };
}
function wav(index = 0, changes = {}) {
  // Container-only fixture; native format/quality validation is deliberately not simulated here.
  const buffer = new ArrayBuffer(44), data = new Uint8Array(buffer), view = new DataView(buffer);
  data.set(new TextEncoder().encode('RIFF')); view.setUint32(4, 36, true);
  data.set(new TextEncoder().encode('WAVE'), 8); data[43] = index;
  return { name: `source-${index}.wav`, size: data.length, arrayBuffer: async () => buffer, ...changes };
}
function assign(h, change = () => {}) {
  for (let index = 0; index < 16; index++) {
    const id = `stem-${Math.floor(index / 4) + 1}-${index % 4 + 1}`;
    const file = wav(index); change(file, index); h.file(`${id}-file`, file);
  }
}
async function prepare(h, profile = 'graph-v3') {
  await h.app.showStemCreation();
  h.input('stem-project-name', 'My own stems'); h.input('stem-profile', profile);
  h.input('stem-license-all', 'Original recordings, created and owned by me.'); h.click('apply-stem-license');
  assign(h);
}
function envelope(request) {
  const bytes = Buffer.from(request.options.body);
  assert.equal(bytes.subarray(0, 8).toString('ascii'), 'BUGUSTM1');
  const length = bytes.readUInt32LE(8);
  return { bytes, manifest: JSON.parse(bytes.subarray(12, 12 + length).toString('utf8')), offset: 12 + length };
}

function completed(h, { kind = 'check-stems', status = 'succeeded', checkStatus = 'passed', issue, changes = {} } = {}) {
  const request = h.posts().at(-1);
  const parsed = envelope(request);
  return {
    id: 'checked-op', kind, status, phase: status === 'succeeded' ? 'completed' : 'failed',
    cancellable: false, cancelRequested: false, receiptStatus: 'persisted', sessionId: null, diagnostics: [],
    stemCheck: {
      schema: 'bugu.sme.web-stem-check/v1', status: checkStatus,
      archiveSha256: request.options.headers['X-Bugu-Archive-Sha256'], recipeSha256: 'f'.repeat(64),
      sourceCount: 16, sourceBytes: parsed.manifest.scenes.flatMap(scene => scene.stems).reduce((sum, stem) => sum + stem.bytes, 0),
      ...(issue ? { issue } : {}),
    }, ...changes,
  };
}
function respond(h, options = {}) {
  h.fetchWith(url => url === '/api/projects/check-stems' || url === '/api/projects/from-stems'
    ? ok({ operationId: 'checked-op' }) : url === '/api/operations/checked-op' ? ok(completed(h, options)) : rejected());
}
const sourceIssue = {
  code: 'InvalidSampleRate', field: 'sample_rate', sceneIndex: 2, stemIndex: 1,
  message: 'Expected 48000 Hz, received 44100 Hz.',
};

test('read-only check is a separate non-submit action with truthful scope and native-only compatibility copy', () => {
  assert.match(html, /id="check-stems" type="button"/);
  assert.match(html, /id="stem-check-result"[^>]+role="status"[^>]+aria-live="polite"/);
  for (const copy of ['原生只读检查', '检查不创建项目', '不切换当前工作副本', '创建前也会自动重新检查']) assert.ok(html.includes(copy), copy);
});

test('check requires its exact boolean capability and never falls through to creation', async () => {
  for (const value of [undefined, false, 'true', 1]) {
    const h = await harness({ capabilities: { stemProjectPreflightV1: value } });
    await prepare(h); assert.equal(h.element('check-stems').disabled, true); await h.check();
    h.click('check-stems'); await settle(); assert.equal(h.posts().length, 0);
    assert.equal(h.element('confirm-stem-create').disabled, false);
  }
  const h = await harness({ capabilities: { stemProjectCreateV3: false } });
  await prepare(h); assert.equal(h.element('check-stems').disabled, false);
  assert.equal(h.element('confirm-stem-create').disabled, true); respond(h); await h.check();
  assert.equal(h.posts()[0].url, '/api/projects/check-stems');
});

test('check and creation share byte-identical envelopes for both fixed profiles', async () => {
  for (const profile of ['graph-v3', 'graph-cue-v3']) {
    const check = await harness(), create = await harness();
    await prepare(check, profile); await prepare(create, profile);
    await check.check(); await create.submit();
    const a = check.posts()[0], b = create.posts()[0];
    assert.equal(a.url, '/api/projects/check-stems'); assert.equal(b.url, '/api/projects/from-stems');
    assert.deepEqual(Buffer.from(a.options.body), Buffer.from(b.options.body));
    assert.deepEqual({ ...a.options.headers }, { ...b.options.headers });
    assert.equal(parseStemUpload(Buffer.from(a.options.body)).sources.length, 16);
    const stored = JSON.parse(check.values.get('bugu.editor.pending'));
    assert.equal(stored.kind, 'check-stems'); assert.equal(stored.path, a.url);
    assert.deepEqual(Object.keys(stored.body), ['name', 'manifest', 'archiveSha256', 'archiveBytes', 'instanceId']);
    assert.equal(stored.body.archiveSha256, createHash('sha256').update(a.options.body).digest('hex'));
    assert.equal(check.element('stem-create-dialog').open, true);
  }
});

test('success keeps the active session and all files, displays all-sixteen compatibility, and creation still rechecks', async () => {
  const h = await harness(); const original = session(); h.app.setSession(original); await prepare(h, 'graph-cue-v3');
  const files = Array.from({ length: 16 }, (_, index) => h.element(`stem-${Math.floor(index / 4) + 1}-${index % 4 + 1}-file`).files[0]);
  respond(h, { changes: { sessionId: 'must-not-open', session: session({ id: 'must-not-open' }), project: { id: 'must-not-register', name: 'Wrong project' } } });
  await h.check();
  assert.equal(h.app.getSession(), original); assert.equal(h.app.getPending(), null); assert.equal(h.bootstrap.projects.length, 0);
  assert.equal(h.requests.some(request => request.url.includes('/api/sessions/')), false);
  assert.equal(h.element('stem-create-dialog').open, true);
  assert.equal(h.element('stem-check-result').hidden, false);
  assert.match(h.element('stem-check-result').textContent, /全部 16 个音源已通过原生检查/);
  assert.match(h.element('stem-check-result').textContent, /出口 Cue V3/);
  assert.match(h.element('stem-check-result').textContent, /创建时仍会重新检查/);
  assert.equal(h.element('stem-1-1-file').files[0], files[0]);
  h.fetchWith(() => rejected()); await h.submit();
  assert.equal(h.posts().length, 2); assert.equal(h.posts()[1].url, '/api/projects/from-stems');
  assert.equal(h.posts()[1].options.headers['X-Bugu-Request-Id'], 'request-2');
});

test('the first failing source uses immutable zero-based manifest mapping and is immediately correctable', async () => {
  const h = await harness(); await prepare(h);
  h.input('stem-scene-3', 'Chorus'); h.input('stem-3-2-name', 'Bass');
  respond(h, { status: 'failed', checkStatus: 'failed', issue: sourceIssue }); await h.check();
  const panel = h.element('stem-check-result');
  assert.equal(panel.hidden, false); assert.match(panel.textContent, /场景 3（Chorus）· 音源 2（Bass，source-9.wav）/);
  assert.match(panel.textContent, /InvalidSampleRate/); assert.match(panel.textContent, /首先失败项/);
  assert.equal(h.element('stem-3-2-file').getAttribute('aria-invalid'), 'true');
  assert.equal(h.element('stem-3-2-file').focused, true);
  for (const id of ['stem-1-1-file', 'stem-3-1-file', 'stem-4-4-file']) assert.equal(h.element(id).getAttribute('aria-invalid'), null);
  assert.equal(h.element('stem-3-2-file').disabled, false); assert.equal(h.app.getPending(), null);
  h.file('stem-3-2-file', wav(99)); assert.equal(panel.hidden, true);
  assert.equal(h.element('stem-3-2-file').getAttribute('aria-invalid'), null);
  respond(h); await h.check(); assert.match(panel.textContent, /全部 16/);
  assert.equal(h.posts().length, 2); assert.notEqual(h.posts()[0].options.headers['X-Bugu-Request-Id'], h.posts()[1].options.headers['X-Bugu-Request-Id']);
});

test('unknown, global, partial or out-of-range issues never fabricate a failed source or sixteen per-source statuses', async () => {
  for (const indices of [{}, { sceneIndex: 3 }, { sceneIndex: -1, stemIndex: 0 }, { sceneIndex: 0, stemIndex: 4 }]) {
    const h = await harness(); await prepare(h);
    respond(h, { status: 'failed', checkStatus: 'failed', issue: { code: 'InvalidRecipe', message: 'Recipe rejected.', ...indices } });
    await h.check(); const text = h.element('stem-check-result').textContent;
    assert.match(text, /本次音源检查/); assert.doesNotMatch(text, /· 音源/); assert.doesNotMatch(text, /全部 16 个音源已通过/);
    for (let index = 0; index < 16; index++) assert.equal(h.element(`stem-${Math.floor(index / 4) + 1}-${index % 4 + 1}-file`).getAttribute('aria-invalid'), null);
  }
});

test('create automatically rejected by native preflight reopens unchanged selection and permits a new corrected request', async () => {
  const h = await harness(); const original = session(); h.app.setSession(original); await prepare(h, 'graph-cue-v3');
  const file = h.element('stem-3-2-file').files[0]; h.input('stem-scene-3', 'CustomScene');
  respond(h, { kind: 'create', status: 'failed', checkStatus: 'failed', issue: sourceIssue }); await h.submit();
  assert.equal(h.app.getSession(), original); assert.equal(h.app.getPending(), null);
  assert.equal(h.element('stem-create-dialog').open, true); assert.equal(h.element('stem-3-2-file').files[0], file);
  assert.equal(h.element('stem-profile').value, 'graph-cue-v3'); assert.equal(h.element('stem-scene-3').value, 'CustomScene');
  assert.match(h.element('stem-check-result').textContent, /创建前检查未通过，未发布项目/);
  assert.equal(h.requests.some(request => request.url.includes('/api/sessions/')), false);
  h.file('stem-3-2-file', wav(55)); h.fetchWith(() => rejected()); await h.submit();
  assert.equal(h.posts().length, 2); assert.equal(h.posts()[1].url, '/api/projects/from-stems');
  assert.equal(h.posts()[1].options.headers['X-Bugu-Request-Id'], 'request-2');
});

test('every selection or metadata change immediately invalidates displayed compatibility', async () => {
  const changes = [
    h => h.file('stem-4-4-file', wav(15)), h => h.input('stem-project-name', 'Changed project'),
    h => h.input('stem-profile', 'graph-cue-v3'), h => h.input('stem-scene-2', 'ChangedScene'),
    h => h.input('stem-2-2-name', 'ChangedStem'), h => h.input('stem-2-2-license', 'Changed license'),
    h => h.click('clear-stem-files'), h => h.click('stem-2-2-clear'),
    h => { h.input('stem-license-all', 'Replacement declaration'); h.click('apply-stem-license'); },
    h => { h.element('stem-1-1-name').value = 'ProgrammaticChange'; h.app.render(); },
    h => { h.element('stem-1-1-file').files = [wav(0)]; h.app.render(); },
  ];
  for (const change of changes) {
    const h = await harness(); await prepare(h); respond(h); await h.check();
    assert.equal(h.element('stem-check-result').hidden, false); change(h);
    assert.equal(h.element('stem-check-result').hidden, true);
    assert.equal(h.element('notice').hidden, true);
  }
});

test('late checks never relabel a changed source, reopen a closed modal, or replace a newer session', async () => {
  for (const change of ['file', 'metadata', 'close', 'session']) {
    const h = await harness(); await prepare(h); const poll = deferred();
    h.fetchWith(url => url === '/api/projects/check-stems' ? ok({ operationId: 'checked-op' }) : poll.promise);
    const checking = h.check(); await until(() => h.app.getPending()?.operationId === 'checked-op');
    if (change === 'file') h.file('stem-3-2-file', wav(44));
    if (change === 'metadata') h.input('stem-scene-3', 'NewerScene');
    if (change === 'close') h.element('stem-create-dialog').close();
    if (change === 'session') h.app.setSession(session({ id: 'newer' }));
    poll.resolve(ok(completed(h, { status: 'failed', checkStatus: 'failed', issue: sourceIssue })));
    await checking; assert.equal(h.element('stem-check-result').hidden, true, change);
    assert.equal(h.element('stem-3-2-file').getAttribute('aria-invalid'), null, change);
    if (change === 'close') assert.equal(h.element('stem-create-dialog').open, false);
    if (change === 'session') assert.equal(h.app.getSession().id, 'newer');
    const diagnostic = h.app.getLogs().find(entry => entry.code === 'stem_check_failed');
    assert.match(diagnostic.message, /场景 3（scene3）· 音源 2（stem2，source-9.wav）/);
    assert.doesNotMatch(diagnostic.message, /NewerScene|source-44.wav/);
    assert.match(h.element('notice-text').textContent, /未套用旧检查结果/);
  }
});

test('failed-create preflight cannot reopen or clear a newer selection or session', async () => {
  const h = await harness(); await prepare(h); const poll = deferred();
  h.fetchWith(url => url === '/api/projects/from-stems' ? ok({ operationId: 'checked-op' }) : poll.promise);
  const creating = h.submit(); await until(() => h.app.getPending()?.operationId === 'checked-op');
  h.app.setSession(session({ id: 'newer' })); h.file('stem-3-2-file', wav(44));
  const newerFile = h.element('stem-3-2-file').files[0];
  poll.resolve(ok(completed(h, { kind: 'create', status: 'failed', checkStatus: 'failed', issue: sourceIssue })));
  await creating; assert.equal(h.app.getSession().id, 'newer'); assert.equal(h.element('stem-create-dialog').open, false);
  assert.equal(h.element('stem-3-2-file').files[0], newerFile); assert.equal(h.element('stem-check-result').hidden, true);
});

test('missing, mismatched or incomplete native receipts never claim compatibility', async () => {
  for (const kind of ['missing', 'archive', 'recipe', 'count', 'bytes', 'receipt', 'operation']) {
    const h = await harness(); await prepare(h);
    h.fetchWith(url => {
      if (url === '/api/projects/check-stems') return ok({ operationId: 'checked-op' });
      const result = completed(h);
      if (kind === 'missing') delete result.stemCheck;
      if (kind === 'archive') result.stemCheck.archiveSha256 = '0'.repeat(64);
      if (kind === 'recipe') result.stemCheck.recipeSha256 = 'not-a-hash';
      if (kind === 'count') result.stemCheck.sourceCount = 15;
      if (kind === 'bytes') result.stemCheck.sourceBytes++;
      if (kind === 'receipt') result.receiptStatus = 'failed';
      if (kind === 'operation') result.status = 'failed';
      return ok(result);
    });
    await h.check(); assert.match(h.element('stem-check-result').textContent, /未确认通过/, kind);
    assert.doesNotMatch(h.element('stem-check-result').textContent, /全部 16 个音源已通过/, kind);
  }
});

test('ambiguous check retries preserve exact bytes and request identity and cannot become a creation', async () => {
  const h = await harness(); await prepare(h); await h.check(); const first = h.posts()[0];
  assert.equal(h.app.getPending().uncertain, true); assert.equal(h.element('confirm-stem-create').disabled, true);
  await h.submit(); h.submitEvent(); await settle(); assert.equal(h.posts().length, 1);
  await h.app.submitPending(); const second = h.posts()[1];
  assert.equal(second.url, '/api/projects/check-stems'); assert.equal(second.options.body, first.options.body);
  assert.deepEqual(second.options.headers, first.options.headers);
  h.file('stem-1-1-file', wav(99, { name: 'source-0.wav' })); await h.check();
  assert.equal(h.posts().length, 2); assert.match(h.element('stem-create-error').textContent, /不符/);
});

test('refresh preserves check metadata only and exact same-file reselection resumes the same operation', async () => {
  const h = await harness(); await prepare(h, 'graph-cue-v3'); await h.check(); const first = h.posts()[0];
  const reloaded = await harness({ stored: [...h.values] });
  assert.equal(reloaded.posts().length, 0); assert.equal(reloaded.app.getPending().kind, 'check-stems');
  await reloaded.app.submitPending(); assert.equal(reloaded.posts().length, 0);
  await reloaded.app.showStemCreation();
  assert.equal(reloaded.element('stem-profile').value, 'graph-cue-v3'); assert.equal(reloaded.element('stem-profile').disabled, true);
  assert.match(reloaded.element('stem-3-2-file-status').textContent, /source-9.wav/);
  assign(reloaded); respond(reloaded); await reloaded.check();
  const resumed = reloaded.posts()[0];
  assert.deepEqual({ ...resumed.options.headers }, { ...first.options.headers });
  assert.deepEqual(Buffer.from(resumed.options.body), Buffer.from(first.options.body));
  assert.equal(reloaded.element('stem-check-result').hidden, false); assert.equal(reloaded.app.getPending(), null);
});

test('different instances and changed capabilities block check replays without retiring metadata', async () => {
  const h = await harness(); await prepare(h); await h.check();
  const different = await harness({ stored: [...h.values], instanceId: 'different' });
  await different.app.submitPending(); assert.equal(different.posts().length, 0); assert.ok(different.app.getPending());
  h.bootstrap.capabilities.stemProjectPreflightV1 = false; await h.app.submitPending();
  assert.equal(h.posts().length, 1); assert.ok(h.app.getPending());
});

test('cancel, Escape, direct close and pagehide stop check preparation before admission', async () => {
  for (const action of ['cancel', 'escape', 'close', 'pagehide']) {
    const h = await harness(); await prepare(h); const read = deferred();
    h.file('stem-1-1-file', wav(0, { arrayBuffer: () => read.promise })); const checking = h.check(); await settle();
    if (action === 'cancel') h.click('cancel-stem-create');
    if (action === 'escape') h.element('stem-create-dialog').escape();
    if (action === 'close') h.element('stem-create-dialog').close();
    if (action === 'pagehide') h.emitWindow('pagehide');
    read.resolve(await wav().arrayBuffer()); await checking;
    assert.equal(h.posts().length, 0, action); assert.equal(h.app.getPending(), null, action);
  }
});

test('repeated check click and form Enter never double-submit or publish, and admitted checks cannot be cancelled', async () => {
  const h = await harness(); await prepare(h); const poll = deferred();
  h.fetchWith(url => url === '/api/projects/check-stems' ? ok({ operationId: 'checked-op' }) : poll.promise);
  h.click('check-stems'); h.click('check-stems'); h.submitEvent();
  await until(() => h.app.getPending()?.operationId === 'checked-op');
  assert.equal(h.posts().length, 1); assert.equal(h.posts()[0].url, '/api/projects/check-stems');
  assert.equal(h.app.getPending().cancellable, false); assert.equal(h.element('cancel-operation').hidden, true);
  h.app.getPending().cancellable = true; await h.app.cancelOperation(); h.submitEvent(); h.click('check-stems'); await settle();
  assert.equal(h.posts().length, 1); poll.resolve(ok(completed(h)));
  await until(() => h.app.getPending() === null); assert.equal(h.posts().length, 1);
});


test('the browser-queued programmatic close event cannot orphan failed-create correction', async () => {
  const h = await harness(); await prepare(h); const dialog = h.element('stem-create-dialog'), poll = deferred();
  dialog.close = function () {
    if (!this.open) return;
    this.open = false;
    setTimeout(() => this.emit('close'), 0);
  };
  h.fetchWith(url => url === '/api/projects/from-stems' ? ok({ operationId: 'checked-op' }) : poll.promise);
  const creating = h.submit(); await until(() => h.app.getPending()?.operationId === 'checked-op'); await settle();
  poll.resolve(ok(completed(h, { kind: 'create', status: 'failed', checkStatus: 'failed', issue: sourceIssue })));
  await creating; assert.equal(dialog.open, true); assert.equal(h.element('stem-check-result').hidden, false);
  assert.match(h.element('stem-check-result').textContent, /场景 3/);
});


test('independent WAV preparation is wired into app admission without changing project, pending or tray', async () => {
  const h = await harness({ capabilities: { wavPreparationV1: true } });
  const original = session(); h.app.setSession(original);
  h.input('stem-project-name', 'Untouched project form');
  h.click('open-wav-preparation'); assert.equal(h.element('wav-preparation-dialog').open, true);
  h.file('wav-preparation-file', wav()); h.input('wav-preparation-license', 'My recording.'); h.input('wav-preparation-start', '0.001');
  h.element('wav-preparation-ack').checked = true; h.element('wav-preparation-ack').emit('change');
  h.element('wav-preparation-form').emit('submit');
  await until(() => h.posts().length === 1); await settle();
  assert.equal(h.posts()[0].url, '/api/audio/prepare-wav');
  assert.equal(h.app.getPending(), null, 'preparation never masquerades as project Pending');
  assert.equal(h.app.getSession(), original); assert.equal(h.element('stem-project-name').value, 'Untouched project form');
  assert.equal(h.element('new-stem-project').disabled, true, 'admission is shared while a preparation result is unknown');
  h.click('close-wav-preparation'); assert.equal(h.element('wav-preparation-dialog').open, false);
  assert.equal(h.posts().length, 1); assert.equal(h.element('new-stem-project').disabled, true, 'close is not cancellation');
});

test('missing optional preparation capability preserves existing app creation controls', async () => {
  const h = await harness();
  assert.equal(h.element('open-wav-preparation').disabled, true);
  assert.equal(h.element('new-stem-project').disabled, false);
  h.click('open-wav-preparation'); assert.equal(h.element('wav-preparation-dialog').open, false);
});


test('preparation download blocks main mutations until finish, error or ownership abort', async () => {
  const bytes = await readFile(new URL('./fixtures/wav-preparation-native-manifest.json', import.meta.url));
  const manifest = JSON.parse(bytes), originalSha = manifest.original.sha256, preparedSha = manifest.prepared.sha256;
  const result = { schema: 'bugu.sme.web-wav-preparation/v1', id: 'preparation-1', request: manifest.request, nativeManifest: manifest,
    restored: true, recoveryScope: 'original-owner-only', restoreHandles: 'current-server-only',
    downloads: Object.fromEntries(['original', 'derived', 'manifest', 'package'].map(role => [role, {
      url: `/api/audio/preparations/preparation-1/${role}`, filename: role === 'original' ? 'original.wav' : role === 'derived' ? 'prepared.wav' : role === 'manifest' ? 'manifest.json' : 'preparation.zip',
      sha256: role === 'original' ? originalSha : role === 'derived' ? preparedSha : role === 'manifest' ? createHash('sha256').update(bytes).digest('hex') : 'd'.repeat(64),
      bytes: role === 'original' ? manifest.original.bytes : role === 'derived' ? manifest.prepared.bytes : role === 'manifest' ? bytes.length : 100,
      mediaType: role === 'package' ? 'application/zip' : role === 'manifest' ? 'application/json' : 'audio/wav',
    }])) };
  const saved = { schema: 'bugu.sme.browser-wav-preparation/v1', kind: 'restore-preparation', instanceId: 'launch', requestId: 'restore-request',
    requestJson: null, envelopeSha256: null, envelopeBytes: null, candidateId: 'candidate-1', catalogFingerprint: 'a'.repeat(64),
    originalSha256: originalSha, preparedSha256: preparedSha, operationId: 'restore-operation', status: 'succeeded' };
  const controls = ['new-stem-project', 'validate', 'save-as', 'close-project'];
  for (const outcome of ['finish', 'error', 'close', 'file-change']) {
    const h = await harness({ capabilities: { wavPreparationV1: true }, stored: [['bugu.editor.wav-preparation', JSON.stringify(saved)]] });
    const original = session(); h.app.setSession(original);
    h.fetchWith(() => ok({ id: 'restore-operation', kind: 'restore-preparation', status: 'succeeded', receiptStatus: 'persisted', wavPreparation: result }));
    h.click('open-wav-preparation'); h.click('check-wav-preparation'); await until(() => h.element('wav-preparation-result').children.length > 0);
    await until(() => controls.every(id => !h.element(id).disabled));
    const download = deferred(); h.fetchWith(() => download.promise);
    const link = h.element('wav-preparation-result').children.find(child => child.tag === 'a' && child.href.endsWith('/manifest'));
    link.emit('click');
    for (const id of controls) assert.equal(h.element(id).disabled, true, `${outcome}: ${id} while downloading`);
    const active = h.requests.at(-1); assert.equal(active.url, result.downloads.manifest.url);
    if (outcome === 'close') h.click('close-wav-preparation');
    else if (outcome === 'file-change') h.file('wav-preparation-file', wav(99));
    if (outcome === 'close' || outcome === 'file-change') {
      assert.equal(active.options.signal.aborted, true);
      for (const id of controls) assert.equal(h.element(id).disabled, false, `${outcome}: ${id} after abort`);
    }
    download.resolve(outcome === 'error' ? rejected() : new Response(bytes, { headers: { 'Content-Length': String(bytes.length) } }));
    await until(() => controls.every(id => !h.element(id).disabled)); await settle();
    assert.equal(h.app.getSession(), original); assert.equal(h.app.getPending(), null); assert.equal(h.posts().length, 0);
    if (outcome === 'finish') await until(() => /交给浏览器下载/.test(h.element('wav-preparation-message').textContent));
    if (outcome === 'close' || outcome === 'file-change') assert.equal(h.element('wav-preparation-result').hidden, true);
  }
});
