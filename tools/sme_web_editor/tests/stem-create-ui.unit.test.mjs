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
const source = strip(await readFile(new URL('../web/route_audition.ts', import.meta.url), 'utf8')) + '\n' +
  strip(await readFile(new URL('../web/app.ts', import.meta.url), 'utf8')).replace('void initialize();', `globalThis.app = {
    initialize, setSession, render, showStemCreation, createFromStems, submitPending, cancelOperation,
    getPending: () => pending, getSession: () => session,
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
    explicitGraphV3: true, graphBuildV3: true, stemProjectCreateV3: true, maxActions: 15, maxGenerations: 8, ...capabilities,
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

test('separate accessible 4 x 4 form has explicit slots and truthful format, license and persistence copy', () => {
  const dialog = html.match(/<dialog id="stem-create-dialog"[\s\S]+?<\/dialog>/)[0];
  // 16 manual slot pickers plus the optional original-file tray picker.
  assert.equal([...dialog.matchAll(/type="file"/g)].length, 17);
  for (let scene = 1; scene <= 4; scene++) for (let stem = 1; stem <= 4; stem++) {
    const id = `stem-${scene}-${stem}`;
    for (const field of ['name', 'file', 'license']) assert.ok(dialog.includes(`for="${id}-${field}"`));
    assert.ok(dialog.includes(`id="${id}-clear" type="button"`));
    assert.ok(dialog.includes(`id="${id}-license" type="text" maxlength="1024" required`));
  }
  for (const copy of ['单声道', '48 kHz', '384000 帧', '16 MiB', '不转换', '不重采样', '不裁剪', '原生工具最终验证', '不会自动指定许可证', '不保存 WAV 字节', '不支持取消发布']) assert.ok(dialog.includes(copy), copy);
  assert.equal([...html.matchAll(/\bid="([^"]+)"/g)].length, new Set([...html.matchAll(/\bid="([^"]+)"/g)].map(item => item[1])).size);
});

test('own WAV creation is independent of recipes and strictly gated by the separate boolean capability', async () => {
  const h = await harness(); assert.equal(h.element('new-project').disabled, true);
  assert.equal(h.element('new-stem-project').disabled, false); await h.app.showStemCreation();
  assert.equal(h.element('stem-create-dialog').open, true);
  for (const value of [undefined, false, 'true', 1]) {
    const x = await harness({ capabilities: { stemProjectCreateV3: value, graphCreateV3: true } });
    assert.equal(x.element('new-stem-project').disabled, true); await x.app.showStemCreation();
    assert.equal(x.element('stem-create-dialog').open, false); await x.submit(); assert.equal(x.posts().length, 0);
  }
});

test('ordinary and Cue send the exact bounded manifest, ordered WAV bytes and full-body identity headers', async () => {
  for (const profile of ['graph-v3', 'graph-cue-v3']) {
    const h = await harness(); await prepare(h, profile);
    h.input('stem-scene-2', 'SecondScene'); h.input('stem-2-3-name', 'Alternate'); h.input('stem-2-3-license', 'CC BY 4.0, source by Example');
    assert.equal(h.posts().length, 0); await h.submit();
    assert.equal(h.posts().length, 1); const request = h.posts()[0], { bytes, manifest, offset } = envelope(request);
    assert.equal(request.url, '/api/projects/from-stems');
    assert.equal(manifest.schema, 'bugu.sme.stem-upload/v1'); assert.equal(manifest.profile, profile);
    assert.deepEqual(Object.keys(manifest), ['schema', 'profile', 'scenes']);
    assert.equal(manifest.scenes.length, 4); assert.equal(manifest.scenes[1].name, 'SecondScene');
    assert.equal(manifest.scenes[1].stems[2].name, 'Alternate'); assert.equal(manifest.scenes[1].stems[2].license, 'CC BY 4.0, source by Example');
    for (let index = 0; index < 16; index++) {
      const stem = manifest.scenes[Math.floor(index / 4)].stems[index % 4], expected = Buffer.from(await wav(index).arrayBuffer());
      assert.deepEqual(Object.keys(stem), ['name', 'filename', 'bytes', 'sha256', 'license']);
      assert.deepEqual(bytes.subarray(offset + index * 44, offset + (index + 1) * 44), expected);
      assert.equal(stem.sha256, createHash('sha256').update(expected).digest('hex'));
    }
    assert.deepEqual({ ...request.options.headers }, {
      'Content-Type': 'application/octet-stream', 'X-Bugu-Token': 'test', 'X-Bugu-Request-Id': 'request-1',
      'X-Bugu-Import-Name': encodeURIComponent('My own stems'), 'X-Bugu-Archive-Sha256': createHash('sha256').update(bytes).digest('hex'),
      'X-Bugu-Archive-Bytes': String(bytes.length), 'X-Bugu-Instance-Id': 'launch',
    });
    assert.equal(request.options.mode, 'same-origin'); assert.equal(request.options.credentials, 'same-origin'); assert.equal(request.options.cache, 'no-store');
    const parsed = parseStemUpload(bytes); assert.equal(parsed.sources.length, 16); assert.equal(parsed.profile, profile);
    const stored = JSON.parse(h.values.get('bugu.editor.pending'));
    assert.deepEqual(stored.body.manifest, manifest); assert.equal(stored.body.archiveBytes, bytes.length);
    assert.deepEqual(Object.keys(stored.body), ['name', 'manifest', 'archiveSha256', 'archiveBytes', 'instanceId']);
    assert.equal(stored.kind, 'create'); assert.equal(stored.path, request.url); assert.equal(stored.operationId, null);
  }
});

test('licenses start empty and apply-all only copies an explicit valid declaration', async () => {
  const h = await harness(); await h.app.showStemCreation(); h.input('stem-project-name', 'Original'); assign(h);
  assert.equal(h.element('stem-1-1-license').value, ''); h.click('apply-stem-license');
  assert.equal(h.element('stem-1-1-license').value, ''); await h.submit(); assert.equal(h.posts().length, 0);
  h.input('stem-license-all', 'Self-created original work'); h.click('apply-stem-license');
  assert.equal(h.element('stem-4-4-license').value, 'Self-created original work');
  h.input('stem-4-4-license', 'Different licensed source'); await h.submit();
  assert.equal(envelope(h.posts()[0]).manifest.scenes[3].stems[3].license, 'Different licensed source');
});

test('invalid identifiers, duplicates, profiles and project display names never upload or fall back', async () => {
  const cases = [
    ['stem-scene-1', '1scene'], ['stem-scene-1', 'a'.repeat(33)], ['stem-scene-2', 'scene1'], ['stem-scene-1', '场景'],
    ['stem-1-1-name', '../outside'], ['stem-1-2-name', 'stem1'], ['stem-1-1-name', ''],
    ['stem-project-name', ' leading'], ['stem-project-name', 'trailing '], ['stem-project-name', 'a'.repeat(49)], ['stem-profile', 'recipe'],
  ];
  for (const [id, value] of cases) {
    const h = await harness(); await prepare(h); h.input(id, value); await h.submit();
    assert.equal(h.posts().length, 0, `${id}=${value}`); assert.equal(h.element('stem-create-dialog').open, true);
    assert.equal(h.element('stem-create-error').hidden, false);
  }
});

test('license and filename validation matches UTF-8 limits, Unicode controls and valid scalar values', async () => {
  for (const license of ['', ' leading', 'trailing ', 'line\nline', 'tab\ttext', '\u0085', '\ud800', '界'.repeat(342)]) {
    const h = await harness(); await prepare(h); h.input('stem-1-1-license', license); await h.submit(); assert.equal(h.posts().length, 0, JSON.stringify(license));
  }
  for (const name of ['../escape.wav', 'a\\b.wav', 'audio.mp3', '\u0085.wav', '\ud800.wav', 'a'.repeat(252) + '.wav']) {
    const h = await harness(); await prepare(h); h.file('stem-1-1-file', wav(0, { name })); await h.submit(); assert.equal(h.posts().length, 0, name);
  }
  const h = await harness(); await prepare(h); h.input('stem-1-1-license', '界'.repeat(341) + 'x'); h.file('stem-1-1-file', wav(0, { name: '合法.wav' })); await h.submit(); assert.equal(h.posts().length, 1);
});

test('missing, empty, oversized, changed-size, wrong magic and RIFF-length files fail before admission', async () => {
  const corrupt = new Uint8Array(await wav().arrayBuffer()); corrupt[4] = 0;
  const cases = [undefined, wav(0, { size: 0 }), wav(0, { size: 16 * 1024 * 1024 }), wav(0, { size: 45 }),
    wav(0, { arrayBuffer: async () => new ArrayBuffer(44) }), wav(0, { arrayBuffer: async () => corrupt.buffer })];
  for (const file of cases) {
    const h = await harness(); await prepare(h); h.file('stem-1-1-file', file); await h.submit();
    assert.equal(h.posts().length, 0); assert.equal(h.app.getPending(), null); assert.equal(h.element('stem-create-error').hidden, false);
  }
});

test('individual clear and clear-all reset only file selections, preserving explicit names, profile and declarations', async () => {
  const h = await harness(); await prepare(h, 'graph-cue-v3'); h.click('stem-1-1-clear');
  assert.equal(h.element('stem-1-1-file').files.length, 0); assert.equal(h.element('stem-1-2-file').files.length, 1);
  assert.equal(h.element('stem-1-1-name').value, 'stem1'); assert.ok(h.element('stem-1-1-license').value);
  h.click('clear-stem-files'); assert.equal(h.element('stem-4-4-file').files.length, 0);
  assert.equal(h.element('stem-profile').value, 'graph-cue-v3'); assert.equal(h.element('stem-project-name').value, 'My own stems');
  await h.submit(); assert.equal(h.posts().length, 0);
});

test('ordinary form Enter/click and repeated open cannot produce a duplicate request after immediate rejection', async () => {
  const h = await harness(); await Promise.all([h.app.showStemCreation(), h.app.showStemCreation(), h.app.showStemCreation()]);
  assert.equal(h.element('stem-create-dialog').showCount, 1); await prepare(h); h.fetchWith(() => rejected(400));
  h.submitEvent(); h.submitEvent(); await until(() => h.posts().length === 1); await settle(); h.submitEvent(); await settle();
  assert.equal(h.posts().length, 1); assert.equal(h.app.getPending(), null); assert.equal(h.element('stem-create-dialog').open, false);
});

test('Cancel, Escape, direct close and pagehide invalidate outstanding reads and queued submission', async () => {
  for (const action of ['cancel', 'escape', 'close', 'pagehide']) {
    const h = await harness(); await prepare(h); const read = deferred(); h.file('stem-1-1-file', wav(0, { arrayBuffer: () => read.promise }));
    const submission = h.submit(); await settle();
    if (action === 'cancel') h.click('cancel-stem-create');
    if (action === 'escape') h.element('stem-create-dialog').escape();
    if (action === 'close') h.element('stem-create-dialog').close();
    if (action === 'pagehide') h.emitWindow('pagehide');
    read.resolve(await wav().arrayBuffer()); await submission; h.submitEvent(); await settle();
    assert.equal(h.posts().length, 0, action); assert.equal(h.app.getPending(), null);
  }
});

test('changed file, fields, session/revision, busy state or capability invalidate an outstanding preparation', async () => {
  for (const action of ['file', 'name', 'profile', 'license', 'session', 'revision', 'busy', 'capability']) {
    const h = await harness(); h.app.setSession(session()); await prepare(h); const read = deferred();
    h.file('stem-1-1-file', wav(0, { arrayBuffer: () => read.promise })); const submission = h.submit(); await settle();
    if (action === 'file') h.file('stem-1-1-file', wav(0));
    if (action === 'name') h.input('stem-scene-1', 'Changed');
    if (action === 'profile') h.input('stem-profile', 'graph-cue-v3');
    if (action === 'license') h.input('stem-1-1-license', 'Changed declaration');
    if (action === 'session') h.app.setSession(session({ id: 'newer' }));
    if (action === 'revision') h.app.setSession(session({ revision: 2 }));
    if (action === 'busy') h.app.busy(true);
    if (action === 'capability') h.bootstrap.capabilities.stemProjectCreateV3 = false;
    read.resolve(await wav().arrayBuffer()); await submission; assert.equal(h.posts().length, 0, action);
  }
});

test('dirty leave confirmation cannot authorize a newer session, cancellation or a new busy task', async () => {
  for (const action of ['cancel', 'escape', 'session', 'busy', 'confirm']) {
    const h = await harness(), original = session(); original.draft.dirty = true; h.app.setSession(original);
    const opening = h.app.showStemCreation(); await h.app.showStemCreation(); assert.equal(h.element('confirm-dialog').showCount, 1);
    if (action === 'session') h.app.setSession(session({ id: 'newer' }));
    if (action === 'busy') h.app.busy(true);
    if (action === 'escape') h.element('confirm-dialog').escape(); else h.element('confirm-dialog').close(action === 'cancel' ? 'cancel' : 'confirm');
    await opening; assert.equal(h.element('stem-create-dialog').open, action === 'confirm', action); assert.equal(h.posts().length, 0);
  }
});

test('new session or cancel/reopen never silently changes the explicitly selected Cue profile', async () => {
  const h = await harness(); h.app.setSession(session()); await prepare(h, 'graph-cue-v3');
  h.app.setSession(session({ id: 'newer' })); assert.equal(h.element('confirm-stem-create').disabled, true);
  await h.submit(); assert.equal(h.posts().length, 0); assert.match(h.element('stem-create-error').textContent, /工作副本已变化/);
  h.click('cancel-stem-create'); await h.app.showStemCreation(); assert.equal(h.element('stem-profile').value, 'graph-cue-v3');
  await h.submit(); assert.equal(envelope(h.posts()[0]).manifest.profile, 'graph-cue-v3');
});

test('recovery lookup cannot admit a stale modal or newer session while the server identity is awaited', async () => {
  for (const action of ['cancel', 'session']) {
    const h = await harness(); await prepare(h); const lookup = deferred(); let read = false;
    h.app.forgetRecovery(); h.recoveryWith(() => { read = true; return lookup.promise; });
    const submission = h.submit(); await until(() => read);
    if (action === 'cancel') h.click('cancel-stem-create'); else h.app.setSession(session({ id: 'newer' }));
    lookup.resolve(ok({ scope: 'current-server', instanceId: 'launch', sessions: [], warnings: [], active: null }));
    await submission; assert.equal(h.posts().length, 0); assert.equal(h.app.getPending(), null);
  }
});

test('ambiguous retry reuses byte-identical payload, profile, all metadata and the same request identity', async () => {
  const h = await harness(); await prepare(h, 'graph-cue-v3'); await h.submit(); const original = h.posts()[0];
  assert.equal(h.app.getPending().uncertain, true); await h.app.submitPending(); assert.equal(h.posts().length, 2);
  assert.equal(h.posts()[1].options.body, original.options.body); assert.deepEqual(h.posts()[1].options.headers, original.options.headers);
  await h.app.showStemCreation(); assert.equal(h.element('stem-profile').disabled, true);
  h.file('stem-1-1-file', wav(99, { name: 'source-0.wav' })); await h.submit(); assert.equal(h.posts().length, 2);
  assert.match(h.element('stem-create-error').textContent, /不符/); assert.equal(h.app.getPending().requestId, 'request-1');
});

test('reload keeps metadata only, never auto-uploads and requires exact same-file reselection', async () => {
  const h = await harness(); await prepare(h, 'graph-cue-v3'); await h.submit(); const original = h.posts()[0];
  const reloaded = await harness({ stored: h.values }); assert.equal(reloaded.posts().length, 0);
  assert.match(reloaded.element('notice-text').textContent, /WAV.*重新选择/);
  await reloaded.app.submitPending(); assert.equal(reloaded.posts().length, 0); assert.ok(reloaded.app.getPending());
  await reloaded.app.showStemCreation(); assert.equal(reloaded.element('stem-profile').value, 'graph-cue-v3');
  assert.equal(reloaded.element('stem-project-name').value, 'My own stems'); assert.equal(reloaded.element('stem-1-1-file').files.length, 0);
  assert.match(reloaded.element('stem-1-1-file-status').textContent, /source-0.wav/);
  assign(reloaded); await reloaded.submit(); assert.equal(reloaded.posts().length, 1);
  assert.deepEqual({ ...reloaded.posts()[0].options.headers }, { ...original.options.headers });
  assert.deepEqual(Buffer.from(reloaded.posts()[0].options.body), Buffer.from(original.options.body));
});

test('metadata identity covers changed filenames, mapping, type and declarations even after reload', async () => {
  const h = await harness(); await prepare(h); await h.submit();
  for (const action of ['filename', 'mapping', 'profile', 'license']) {
    const x = await harness({ stored: h.values }); await x.app.showStemCreation(); assign(x);
    if (action === 'filename') x.file('stem-1-1-file', wav(0, { name: 'renamed.wav' }));
    if (action === 'mapping') { x.file('stem-1-1-file', wav(1)); x.file('stem-1-2-file', wav(0)); }
    if (action === 'profile') x.input('stem-profile', 'graph-cue-v3');
    if (action === 'license') x.input('stem-1-1-license', 'Changed license');
    await x.submit(); assert.equal(x.posts().length, 0, action); assert.ok(x.app.getPending()); assert.match(x.element('stem-create-error').textContent, /不符/);
  }
});

test('different server and stale same-page ownership block replay while preserving the original request', async () => {
  const h = await harness(); await prepare(h); await h.submit();
  const x = await harness({ stored: h.values, instanceId: 'different-launch' });
  assert.match(x.element('notice-text').textContent, /不同/); await x.app.showStemCreation(); assign(x); await x.submit();
  assert.equal(x.posts().length, 0); assert.equal(x.app.getPending().requestId, 'request-1');
  h.app.setSession(session({ id: 'newer' })); await h.app.submitPending(); assert.equal(h.posts().length, 1); assert.ok(h.app.getPending());
});

test('admission rejection releases the request, but instance mismatch or an unreadable response remains uncertain', async () => {
  for (const outcome of ['rejected', 'mismatch', 'malformed']) {
    const h = await harness(); await prepare(h);
    h.fetchWith(() => outcome === 'rejected' ? rejected(400) : outcome === 'mismatch' ? rejected(409, 'import_instance_mismatch') : { ok: true, status: 202, json: async () => ({}) });
    await h.submit(); assert.equal(Boolean(h.app.getPending()), outcome !== 'rejected');
    assert.equal(h.posts().length, 1); assert.equal(h.element('stem-create-dialog').open, false);
  }
});

test('admitted publication is never optimistically cancellable, even if a response suggests cancellation', async () => {
  const h = await harness(); await prepare(h); const poll = deferred();
  h.fetchWith(url => url === '/api/projects/from-stems' ? ok({ operationId: 'created-op' }) : poll.promise);
  const submission = h.submit(); await until(() => h.app.getPending()?.operationId === 'created-op');
  assert.equal(h.app.getPending().cancellable, false); assert.equal(h.element('cancel-operation').hidden, true);
  h.app.getPending().cancellable = true; await h.app.cancelOperation(); assert.equal(h.posts().length, 1);
  poll.resolve(rejected()); await submission;
});

test('successful creation loads fresh session, registers output, clears selected bytes and requires a fresh build', async () => {
  const h = await harness(); await prepare(h); const fresh = session({ id: 'created', projectId: 'created-project' });
  h.fetchWith(url => url === '/api/projects/from-stems' ? ok({ operationId: 'created-op' }) :
    url === '/api/operations/created-op' ? ok({ id: 'created-op', kind: 'create', sessionId: 'created', status: 'succeeded', phase: 'completed', cancellable: false, cancelRequested: false, receiptStatus: 'persisted', diagnostics: [], project: { id: 'created-project', name: 'My own stems' } }) :
    url === '/api/sessions/created' ? ok(fresh) : rejected());
  await h.submit(); assert.equal(h.app.getSession().id, 'created'); assert.equal(h.app.getSession().artifact, null);
  assert.equal(h.app.getPending(), null); assert.equal(h.values.has('bugu.editor.pending'), false);
  assert.equal(h.element('stem-1-1-file').files.length, 0); assert.equal(h.bootstrap.projects[0].id, 'created-project');
  assert.match(h.element('notice-text').textContent, /请构建试听/); assert.equal(h.requests.some(request => request.url.includes('/artifacts/')), false);
});

test('late admission, polling and session fetch results never replace newer sessions', async () => {
  for (const pause of ['admission', 'poll', 'session']) {
    const h = await harness(); await prepare(h); const response = deferred(); let paused = false;
    const operation = { id: 'created-op', kind: 'create', sessionId: 'created', status: 'succeeded', phase: 'completed', cancellable: false, cancelRequested: false, receiptStatus: 'persisted', diagnostics: [] };
    h.fetchWith(url => {
      if ((pause === 'admission' && url === '/api/projects/from-stems') || (pause === 'poll' && url === '/api/operations/created-op') || (pause === 'session' && url === '/api/sessions/created')) { paused = true; return response.promise; }
      return url === '/api/projects/from-stems' ? ok({ operationId: 'created-op' }) : url === '/api/operations/created-op' ? ok(operation) : ok(session({ id: 'created' }));
    });
    const submission = h.submit(); await until(() => paused); h.app.setSession(session({ id: 'newer' }));
    response.resolve(pause === 'admission' ? ok({ operationId: 'created-op' }) : pause === 'poll' ? ok(operation) : ok(session({ id: 'created' })));
    await submission; assert.equal(h.app.getSession().id, 'newer', pause);
    if (pause !== 'session') assert.equal(h.requests.some(request => request.url === '/api/sessions/created'), false);
  }
});

test('fixed 6/8 is upload-only, independent capability, exact immutable manifest and 16 source order',async()=>{
 const h=await harness({capabilities:{stemProjectCreateV3:false,fixedMeterCreateV1:true}});await prepare(h,'graph-fixed-meter-v3');
 assert.match(h.element('stem-profile-hint').textContent,/6\/8/);await h.submit();assert.equal(h.posts().length,1);
 const {manifest}=envelope(h.posts()[0]);assert.equal(manifest.schema,'bugu.sme.stem-upload/fixed-meter-v1');assert.equal(manifest.profile,'graph-fixed-meter-v3');
 assert.equal(manifest.bpm,120);assert.equal(manifest.bpm_unit,'quarter');assert.equal(manifest.meter_numerator,6);assert.equal(manifest.meter_denominator,8);assert.deepEqual(manifest.beat_groups,[3,3]);assert.equal(manifest.scenes.length,4);
 const registered=html.match(/<select[^>]*id="create-profile"[\s\S]*?<\/select>/)?.[0]||'';assert.ok(!registered.includes('graph-fixed-meter-v3'));
 for(const value of [undefined,false,'true',1]){const x=await harness({capabilities:{fixedMeterCreateV1:value}});await prepare(x,'graph-fixed-meter-v3');await x.submit();assert.equal(x.posts().length,0);}
});
