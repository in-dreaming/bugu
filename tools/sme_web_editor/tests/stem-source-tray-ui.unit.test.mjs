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
    capturePreparedHandoff, initialize, refreshRecovery, setSession, render, showStemCreation, createFromStems, submitPending, cancelOperation,
    getPending: () => pending, getSession: () => session, getLogs: () => logs, getSlots: () => stemSlots(), getTray: () => stemTray,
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
  const find = id => elements.get(id) || [...elements.values()].flatMap(root => root.querySelectorAll('input,button,p,section')).find(item => item.id === id);
  return {
    app: context.app, bootstrap, values, requests,
    element: find, click: id => find(id).emit('click'),
    input(id, value) { find(id).value = value; find(id).emit(find(id).tag === 'select' ? 'change' : 'input'); },
    file(id, file) { find(id).files = Array.isArray(file) ? file : file ? [file] : []; find(id).emit('change'); },
    emitWindow: (...args) => windowEvents.emit(...args),
    check: () => context.app.createFromStems('check-stems'),
    submit: () => context.app.createFromStems(), submitEvent: () => elements.get('stem-create-form').emit('submit'),
    posts: () => requests.filter(request => request.options?.method === 'POST'),
    digestWith: fn => { context.crypto.subtle = { digest: fn }; },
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

function slotId(index) { return `stem-${Math.floor(index / 4) + 1}-${index % 4 + 1}`; }
function mapSlots(h, count, begin = 0, end = 16) {
  for (let index = begin; index < end; index++) h.input(`${slotId(index)}-source`, String(index % count + 1));
}
async function tray(h, count = 4, files = Array.from({ length: count }, (_, index) => wav(index))) {
  await h.app.showStemCreation(); h.input('stem-project-name', 'Reusable originals');
  h.file('stem-tray-files', files);
  for (let index = 1; index <= count; index++) h.input(`stem-tray-${index}-license`, `Explicit original declaration ${index}`);
  return files;
}

test('tray is accessible, bounded and explicit while manual slot inputs remain available', () => {
  const dialog = html.match(/<dialog id="stem-create-dialog"[\s\S]+?<\/dialog>/)[0];
  assert.match(dialog, /id="stem-tray-files" type="file"[^>]*multiple/);
  assert.equal([...dialog.matchAll(/id="stem-\d-\d-source"/g)].length, 16);
  for (let index = 0; index < 16; index++) {
    assert.ok(dialog.includes(`for="${slotId(index)}-source"`));
    assert.ok(dialog.includes(`id="${slotId(index)}-file" type="file"`));
  }
  for (const copy of ['不是项目素材库', '移除再添加', '不影响手动槽', '相同名称或内容仍是独立条目', '复用也逐槽计入']) assert.ok(dialog.includes(copy), copy);
});

test('1, 4 and 16 original selections require explicit mapping and expand to the unchanged 16-source v1 payload', async () => {
  for (const count of [1, 4, 16]) {
    const h = await harness(); let reads = 0;
    const files = Array.from({ length: count }, (_, index) => wav(index, { arrayBuffer: async () => { reads++; return wav(index).arrayBuffer(); } }));
    await tray(h, count, files);
    const profile = count === 4 ? 'graph-cue-v3' : 'graph-v3'; h.input('stem-profile', profile);
    assert.equal(reads, 0, 'tray addition and declarations never read/hash file bytes');
    assert.equal(h.app.getSlots().filter(slot => slot.file).length, 0);
    assert.match(h.element('stem-selection-status').textContent, /0 \/ 16/);
    await h.check(); assert.equal(h.posts().length, 0); assert.equal(reads, 0);
    mapSlots(h, count); assert.equal(h.posts().length, 0);
    assert.match(h.element('stem-tray-status').textContent, new RegExp(`${count} / 16`));
    assert.match(h.element('stem-selection-status').textContent, /704 \/ 16777216 字节/);
    assert.equal(h.element('stem-tray-warning').hidden, count !== 1);
    assert.match(h.element('stem-tray-1-usage').textContent, new RegExp(`${16 / count} 次分配`));
    respond(h); await h.check(); assert.equal(reads, count, 'read each selected File once during preparation only');
    assert.equal(h.app.getSession(), null, 'check-only never switches session');
    const { bytes, manifest, offset } = envelope(h.posts()[0]);
    assert.deepEqual(Object.keys(manifest), ['schema', 'profile', 'scenes']); assert.equal(manifest.profile, profile);
    const parsed = parseStemUpload(bytes); assert.equal(parsed.sources.length, 16);
    for (let index = 0; index < 16; index++) {
      const stem = manifest.scenes[Math.floor(index / 4)].stems[index % 4];
      assert.equal(stem.filename, files[index % count].name);
      assert.equal(stem.license, `Explicit original declaration ${index % count + 1}`);
      assert.deepEqual(Object.keys(stem), ['name', 'filename', 'bytes', 'sha256', 'license']);
      assert.deepEqual(bytes.subarray(offset + 44 * index, offset + 44 * (index + 1)), Buffer.from(await wav(index % count).arrayBuffer()));
    }
    assert.equal(h.element('stem-check-result').hidden, false);
  }
});

test('empty, over-limit and invalid tray selections are atomic, never fill slots or read files', async () => {
  const h = await harness(); await h.app.showStemCreation();
  h.file('stem-tray-files', []); assert.equal(h.app.getTray().length, 0);
  let reads = 0;
  const file = wav(0, { arrayBuffer: async () => { reads++; throw new Error('unexpected read'); } });
  h.file('stem-tray-files', Array(17).fill(file)); assert.equal(h.app.getTray().length, 0);
  assert.match(h.element('stem-create-error').textContent, /最多 16/);
  h.file('stem-tray-files', [file]); assert.equal(h.app.getTray().length, 1);
  h.file('stem-tray-files', Array(16).fill(file)); assert.equal(h.app.getTray().length, 1);
  for (const invalid of [wav(0, { name: 'no.mp3' }), wav(0, { name: '../bad.wav' }), wav(0, { size: 0 })]) {
    h.file('stem-tray-files', [wav(1), invalid]); assert.equal(h.app.getTray().length, 1);
  }
  h.file('stem-tray-files', []); assert.equal(h.app.getTray().length, 1, 'picker cancel preserves previous entries');
  assert.equal(h.app.getSlots().some(slot => slot.file), false); assert.equal(reads, 0); assert.equal(h.posts().length, 0);
});

test('duplicate basenames, identical bytes and even reselected File objects keep distinct numbered declarations', async () => {
  const h = await harness(); const same = wav(0, { name: 'duplicate.wav' });
  await tray(h, 4, [same, wav(1, { name: 'duplicate.wav' }), wav(0, { name: 'other-name.wav' }), same]);
  mapSlots(h, 4); respond(h); await h.check();
  assert.equal(h.app.getTray().length, 4); assert.equal(h.element('stem-tray-warning').hidden, true);
  const sources = envelope(h.posts()[0]).manifest.scenes[0].stems;
  assert.equal(sources[0].filename, sources[1].filename); assert.notEqual(sources[0].sha256, sources[1].sha256);
  assert.equal(sources[0].sha256, sources[2].sha256); assert.notEqual(sources[0].filename, sources[2].filename);
  assert.equal(sources[0].sha256, sources[3].sha256); assert.notEqual(sources[0].license, sources[3].license);
  assert.match(h.element('stem-selection-status').textContent, /来自 4 份暂存原始文件/);
});

test('missing assignments and expanded byte overflow fail before any reads despite a small tray', async () => {
  const h = await harness(); let reads = 0;
  await tray(h, 1, [wav(0, { size: 2 * 1024 * 1024, arrayBuffer: async () => { reads++; return wav().arrayBuffer(); } })]);
  mapSlots(h, 1, 0, 1); await h.check(); assert.equal(h.posts().length, 0); assert.equal(reads, 0);
  mapSlots(h, 1); assert.match(h.element('stem-tray-status').textContent, /2097152 字节/);
  assert.match(h.element('stem-selection-status').textContent, /33554432 \/ 16777216/);
  await h.check(); assert.equal(h.posts().length, 0); assert.equal(reads, 0); assert.match(h.element('stem-create-error').textContent, /每次复用都计入/);
});

test('per-original declaration links are read-only, live and explicit, including common declaration application', async () => {
  const h = await harness(); await tray(h, 4); mapSlots(h, 4);
  assert.equal(h.element('stem-1-1-license').readOnly, true);
  h.input('stem-tray-1-license', 'New explicit declaration');
  for (let scene = 1; scene <= 4; scene++) assert.equal(h.element(`stem-${scene}-1-license`).value, 'New explicit declaration');
  assert.equal(h.element('stem-1-2-license').value, 'Explicit original declaration 2');
  h.input('stem-license-all', 'Common explicitly asserted license'); h.click('apply-stem-license');
  for (const slot of h.app.getSlots()) assert.equal(h.element(`${slot.id}-license`).value, 'Common explicitly asserted license');
  assert.equal(h.element('stem-tray-3-license').value, 'Common explicitly asserted license');
  h.input('stem-tray-1-license', ''); await h.check(); assert.equal(h.posts().length, 0);
  h.input('stem-tray-1-license', ' leading'); await h.check(); assert.equal(h.posts().length, 0);
  h.input('stem-tray-1-license', 'Restored explicit license'); respond(h); await h.check();
  assert.equal(envelope(h.posts()[0]).manifest.scenes[3].stems[0].license, 'Restored explicit license');
});

test('remove, explicit replacement and clear affect only mapped tray slots, never unrelated manual choices', async () => {
  const h = await harness(); await tray(h, 4); mapSlots(h, 4, 0, 15);
  const manual = wav(88); h.file('stem-4-4-file', manual); h.input('stem-4-4-license', 'Manual declaration');
  h.click('stem-tray-1-remove');
  for (let index = 0; index < 16; index += 4) {
    assert.equal(h.app.getSlots()[index].file, undefined); assert.equal(h.element(`${slotId(index)}-license`).value, '');
  }
  assert.equal(h.app.getSlots()[1].file.name, 'source-1.wav'); assert.equal(h.app.getSlots()[15].file, manual);
  h.file('stem-tray-files', [wav(44)]); assert.equal(h.app.getSlots()[0].file, undefined, 'replacement never silently remaps');
  assert.equal(h.app.getTray().at(-1).id, '5'); h.input('stem-tray-5-license', 'Replacement declaration');
  h.input('stem-1-1-source', '5'); assert.equal(h.app.getSlots()[0].file.name, 'source-44.wav');
  h.click('clear-stem-tray'); assert.equal(h.app.getTray().length, 0);
  assert.equal(h.app.getSlots().filter(slot => slot.file).length, 1); assert.equal(h.app.getSlots()[15].file, manual);
  assert.equal(h.element('stem-4-4-license').value, 'Manual declaration');
  h.click('clear-stem-files'); assert.equal(h.app.getSlots().some(slot => slot.file), false);
  assert.equal(h.element('stem-4-4-license').value, 'Manual declaration');
});

test('switching between manual and tray selection clears old bytes and never revives stale declarations', async () => {
  const h = await harness(); await tray(h, 1); h.file('stem-1-1-file', wav(22)); h.input('stem-1-1-license', 'Manual');
  h.input('stem-1-1-source', '1'); assert.equal(h.element('stem-1-1-file').files.length, 0);
  assert.equal(h.element('stem-1-1-file').disabled, true); assert.equal(h.element('stem-1-1-file').required, false);
  assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 1');
  h.input('stem-1-1-source', ''); assert.equal(h.app.getSlots()[0].file, undefined);
  assert.equal(h.element('stem-1-1-license').value, ''); assert.equal(h.element('stem-1-1-license').readOnly, false);
  h.file('stem-1-1-file', wav(33)); assert.equal(h.app.getSlots()[0].file.name, 'source-33.wav');
  h.input('stem-1-2-source', '1'); h.click('stem-1-2-clear'); assert.equal(h.app.getSlots()[1].file, undefined);
  assert.equal(h.app.getTray().length, 1, 'clearing one assignment retains its original for reuse');
});

test('every accepted tray selection, mapping and declaration edit invalidates an earlier check', async () => {
  for (const change of ['add', 'remove', 'clear', 'mapping', 'license', 'common', 'manual']) {
    const h = await harness(); await tray(h, 4); mapSlots(h, 4); respond(h); await h.check();
    assert.equal(h.element('stem-check-result').hidden, false);
    if (change === 'add') h.file('stem-tray-files', [wav(90)]);
    if (change === 'remove') h.click('stem-tray-1-remove');
    if (change === 'clear') h.click('clear-stem-tray');
    if (change === 'mapping') h.input('stem-1-1-source', '2');
    if (change === 'license') h.input('stem-tray-1-license', 'Changed');
    if (change === 'common') { h.input('stem-license-all', 'Changed all'); h.click('apply-stem-license'); }
    if (change === 'manual') h.input('stem-1-1-source', '');
    assert.equal(h.element('stem-check-result').hidden, true, change); assert.equal(h.posts().length, 1);
  }
});

test('exact retries keep original bytes/identity, but new selection cannot silently replay cached pending bytes', async () => {
  const h = await harness(); await tray(h, 4); mapSlots(h, 4); await h.check(); const original = h.posts()[0];
  await h.app.submitPending(); assert.equal(h.posts()[1].options.body, original.options.body);
  assert.deepEqual(h.posts()[1].options.headers, original.options.headers);
  h.file('stem-tray-files', [wav(99)]); assert.equal(h.posts().length, 2);
  await h.app.submitPending(); assert.equal(h.posts().length, 2, 'new tray selection drops only stale payload, never pending metadata');
  assert.equal(h.app.getPending().requestId, 'request-1'); assert.equal(h.app.getPending().body.manifest.scenes.length, 4);
  h.input('stem-1-1-source', '5'); await h.check(); assert.equal(h.posts().length, 2);
  assert.match(h.element('stem-create-error').textContent, /不符/);
  h.input('stem-1-1-source', '1'); await h.check(); assert.equal(h.posts().length, 3);
  assert.deepEqual(Buffer.from(h.posts()[2].options.body), Buffer.from(original.options.body));
});

test('refresh stores metadata only; tray recovery needs explicit mapping and preserves frozen declarations after check', async () => {
  const first = await harness(); await tray(first, 4); mapSlots(first, 4); await first.check();
  const original = first.posts()[0], stored = JSON.parse(first.values.get('bugu.editor.pending'));
  assert.deepEqual(Object.keys(stored.body), ['name', 'manifest', 'archiveSha256', 'archiveBytes', 'instanceId']);
  assert.equal(JSON.stringify(stored).includes('stemTray'), false); assert.equal(JSON.stringify(stored).includes('arrayBuffer'), false);
  const h = await harness({ stored: [...first.values] }); await h.app.showStemCreation();
  assert.equal(h.app.getTray().length, 0); h.file('stem-tray-files', Array.from({ length: 4 }, (_, index) => wav(index)));
  assert.equal(h.app.getSlots().some(slot => slot.file), false); assert.equal(h.posts().length, 0);
  assert.equal(h.element('stem-tray-1-license').disabled, true);
  await h.app.submitPending(); assert.equal(h.posts().length, 0);
  mapSlots(h, 4); assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 1');
  respond(h); await h.check(); assert.deepEqual(Buffer.from(h.posts()[0].options.body), Buffer.from(original.options.body));
  assert.deepEqual({ ...h.posts()[0].options.headers }, { ...original.options.headers });
  assert.equal(h.app.getPending(), null); assert.equal(h.element('stem-check-result').hidden, false);
  assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 1', 'completed recovery must not blank its declaration');
  h.input('stem-license-all', 'New common license'); h.click('apply-stem-license');
  assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 1', 'recovered file-only links keep exact declared metadata');
  assert.match(h.element('stem-tray-1-usage').textContent, /修改授权请移除后重新添加/);
  h.input('stem-1-1-source', '2');
  assert.equal(h.element('stem-1-1-source').value, '1', 'completed recovery cannot silently put an old declaration on a different file');
  assert.match(h.element('stem-create-error').textContent, /恢复条目仅保留原映射/);
  h.input('stem-1-1-source', '1');
  assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 1');
});

test('recovery can reuse one file with distinct frozen per-slot declarations without merging them', async () => {
  const first = await harness(); await prepare(first); const file = wav(0);
  for (let index = 0; index < 16; index++) { first.file(`${slotId(index)}-file`, file); first.input(`${slotId(index)}-license`, `Original declaration ${index}`); }
  await first.check(); const h = await harness({ stored: [...first.values] }); await h.app.showStemCreation();
  h.file('stem-tray-files', [wav(0)]); mapSlots(h, 1); respond(h); await h.check();
  assert.deepEqual(Buffer.from(h.posts()[0].options.body), Buffer.from(first.posts()[0].options.body));
  for (let index = 0; index < 16; index++) assert.equal(h.element(`${slotId(index)}-license`).value, `Original declaration ${index}`);
});

test('Cancel, Escape, direct close, pagehide and retarget invalidate late tray reads; reopening cannot admit them', async () => {
  for (const change of ['cancel', 'escape', 'close', 'pagehide', 'session']) {
    const h = await harness(); const read = deferred(); await tray(h, 1, [wav(0, { arrayBuffer: () => read.promise })]); mapSlots(h, 1);
    const checking = h.check(); await settle();
    if (change === 'cancel') h.click('cancel-stem-create');
    if (change === 'escape') h.element('stem-create-dialog').escape();
    if (change === 'close') h.element('stem-create-dialog').close();
    if (change === 'pagehide') h.emitWindow('pagehide');
    if (change === 'session') h.app.setSession(session({ id: 'newer' }));
    await h.app.showStemCreation(); read.resolve(await wav().arrayBuffer()); await checking;
    assert.equal(h.posts().length, 0, change); assert.equal(h.app.getPending(), null);
    if (change === 'session') h.click('cancel-stem-create');
    await h.app.showStemCreation(); assert.equal(h.element('stem-create-dialog').open, true);
    assert.equal(h.app.getTray().length, change === 'pagehide' ? 0 : 1);
    if (change !== 'pagehide') { respond(h); await h.check(); assert.equal(h.posts().length, 1); }
  }
});

test('late tray check responses are bound to selection and modal, including close/reopen', async () => {
  const h = await harness(); await tray(h, 4); mapSlots(h, 4); const poll = deferred();
  h.fetchWith(url => url === '/api/projects/check-stems' ? ok({ operationId: 'checked-op' }) : poll.promise);
  const checking = h.check(); await until(() => h.app.getPending()?.operationId === 'checked-op');
  h.element('stem-create-dialog').close();
  poll.resolve(ok(completed(h, { status: 'failed', checkStatus: 'failed', issue: sourceIssue })));
  await checking; assert.equal(h.element('stem-check-result').hidden, true); assert.equal(h.element('stem-create-dialog').open, false);
  await h.app.showStemCreation(); h.input('stem-3-2-source', '1');
  assert.equal(h.element('stem-check-result').hidden, true); assert.equal(h.element('stem-3-2-source').getAttribute('aria-invalid'), null);
});

test('successful creation still produces a fresh independent project and clears the import tray', async () => {
  const h = await harness(); await tray(h, 4); mapSlots(h, 4);
  h.fetchWith(url => url === '/api/projects/from-stems' ? ok({ operationId: 'created-op' }) :
    url === '/api/operations/created-op' ? ok({ id: 'created-op', kind: 'create', sessionId: 'created', status: 'succeeded', phase: 'completed', cancellable: false, cancelRequested: false, receiptStatus: 'persisted', diagnostics: [] }) :
    url === '/api/sessions/created' ? ok(session({ id: 'created' })) : rejected());
  await h.submit(); assert.equal(h.app.getSession().id, 'created'); assert.equal(h.app.getTray().length, 0);
  assert.equal(h.app.getSlots().some(slot => slot.file), false); assert.equal(h.app.getPending(), null);
});


test('late digest completion cannot submit after Cancel, close/reopen, or a newer session', async () => {
  for (const change of ['cancel', 'close', 'session']) {
    const h = await harness(); await tray(h, 1); mapSlots(h, 1);
    const digest = deferred(); let entered = false;
    h.digestWith(async (...args) => { entered = true; await digest.promise; return webcrypto.subtle.digest(...args); });
    const checking = h.check(); await until(() => entered);
    if (change === 'cancel') h.click('cancel-stem-create');
    if (change === 'close') h.element('stem-create-dialog').close();
    if (change === 'session') h.app.setSession(session({ id: 'newer' }));
    await h.app.showStemCreation(); digest.resolve(); await checking;
    assert.equal(h.posts().length, 0, change); assert.equal(h.app.getPending(), null);
    if (change === 'session') h.click('cancel-stem-create');
    await h.app.showStemCreation(); respond(h); await h.check(); assert.equal(h.posts().length, 1);
  }
});


test('same-page retry cannot relink identical bytes to a different live source declaration', async () => {
  const h = await harness(); await tray(h, 2, [wav(0), wav(0)]); mapSlots(h, 2); await h.check();
  const original = h.posts()[0];
  h.input('stem-1-1-source', '2');
  assert.equal(h.element('stem-1-1-source').value, '1');
  assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 1');
  assert.match(h.element('stem-create-error').textContent, /与原槽声明不同/);
  respond(h); await h.check(); assert.equal(h.element('stem-check-result').hidden, false);
  assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 1');
  assert.deepEqual(Buffer.from(h.posts()[1].options.body), Buffer.from(original.options.body));
});


test('native failed-create feedback preserves tray mappings and focuses the explicit failing source selector', async () => {
  const h = await harness(); await tray(h, 4); mapSlots(h, 4);
  respond(h, { kind: 'create', status: 'failed', checkStatus: 'failed', issue: sourceIssue }); await h.submit();
  assert.equal(h.app.getPending(), null); assert.equal(h.app.getTray().length, 4);
  assert.equal(h.element('stem-create-dialog').open, true); assert.equal(h.element('stem-check-result').hidden, false);
  assert.equal(h.element('stem-3-2-source').getAttribute('aria-invalid'), 'true');
  assert.equal(h.element('stem-3-2-source').focused, true);
  assert.match(h.element('stem-check-result').textContent, /场景 3.*source-1.wav/);
  assert.equal(h.app.getSlots().filter(slot => slot.file).length, 16);
  h.input('stem-3-2-source', '3'); assert.equal(h.element('stem-check-result').hidden, true);
});


test('prepared source appends without clearing existing manual or assigned slots, declarations or names',async()=>{
 const h=await harness();await h.app.showStemCreation();
 const original=new File(['original'],'original.wav'), manual=new File(['manual'],'manual.wav');
 h.file('stem-tray-files',original);h.input('stem-tray-1-license','Original license');h.input('stem-1-1-source','1');h.file('stem-1-2-file',manual);
 h.input('stem-project-name','my-draft');const before=h.app.getSlots().map(s=>s.file);
 const prepared=new File([new Uint8Array(768044)],'prepared.wav');await h.app.capturePreparedHandoff('stems', {profile:'mono48k-eight-second/v1',frames:384000})(prepared,()=>true);
 assert.equal(h.app.getTray().length,2);assert.equal(h.app.getTray()[1].file,prepared);assert.equal(h.app.getTray()[1].license,'');
 assert.deepEqual(h.app.getSlots().map(s=>s.file),before);assert.equal(h.element('stem-project-name').value,'my-draft');assert.equal(h.app.getTray()[0].license,'Original license');assert.equal(h.posts().length,0);
 assert.match(h.app.getTray()[1].row.children.at(-1).textContent,/非无损/);
});
for(const invalidation of ['selection','close','instance','pagehide','popstate'])test(`prepared source late transfer rejects ${invalidation}`,async()=>{
 const h=await harness();await h.app.showStemCreation();const receive=h.app.capturePreparedHandoff('stems', {profile:'mono48k-eight-second/v1',frames:384000});
 if(invalidation==='selection')h.input('stem-project-name','changed');if(invalidation==='close')h.click('cancel-stem-create');if(invalidation==='instance')h.app.forgetRecovery();if(['pagehide','popstate'].includes(invalidation))h.emitWindow(invalidation);
 await assert.rejects(receive(new File(['derived'],'prepared.wav'),()=>true));assert.equal(h.app.getTray().length,0);assert.equal(h.posts().length,0);
});
test('prepared source full tray refuses before download without replacing any entry',async()=>{
 const h=await harness();await h.app.showStemCreation();h.file('stem-tray-files',Array.from({length:16},(_,i)=>new File(['x'],`${i}.wav`)));
 const entries=h.app.getTray().slice();assert.throws(()=>h.app.capturePreparedHandoff('stems', {profile:'mono48k-eight-second/v1',frames:384000}),/已满/);assert.deepEqual(h.app.getTray(),entries);
});

test('global prepared source opens a creation form but leaves all slots unassigned',async()=>{
 const h=await harness();const file=new File(['derived'],'prepared.wav');await h.app.capturePreparedHandoff('stems', {profile:'mono48k-eight-second/v1',frames:384000})(file,()=>true);
 assert.equal(h.element('stem-create-dialog').open,true);assert.equal(h.app.getTray().length,1);assert.equal(h.app.getTray()[0].derived,true);assert.match(h.app.getTray()[0].row.children[0].textContent,/衍生文件/);
 assert.ok(h.app.getSlots().every(slot=>!slot.file));assert.equal(h.posts().length,0);
});

for(const [bpm,frames] of [[120,384000],[125,368640],[128,360000],[144,320000],[150,307200]])test(`tempo prepared ${bpm} source requires exact intake and survives only matching submission`,async()=>{
 const h=await harness();await h.app.showStemCreation();const target={profile:'mono48k-four-bar-constant-tempo/v1',bpm,frames};
 assert.throws(()=>h.app.capturePreparedHandoff('stems',target),/不符/);
 h.input('stem-profile','graph-constant-tempo-v3');h.input('stem-bpm',String(bpm));
 assert.throws(()=>h.app.capturePreparedHandoff('stems',{...target,frames:frames+1}),/不符/);
 const file=new File([new Uint8Array(44+2*frames)],'prepared.wav');await h.app.capturePreparedHandoff('stems',target)(file,()=>true);
 assert.equal(h.app.getTray().length,1);assert.equal(h.app.getTray()[0].preparationTarget,target);assert.ok(h.app.getSlots().every(s=>!s.file));assert.equal(h.posts().length,0);
 h.input('stem-1-1-source','1');h.input('stem-project-name','target-test');h.input('stem-bpm',bpm===150?'128':'150');
 await h.app.createFromStems('check-stems');assert.equal(h.posts().length,0);assert.match(h.element('stem-create-error').textContent,/预处理目标不匹配/);
});
for(const stale of ['bpm','profile','close-reopen','session'])test(`tempo destination capture rejects ${stale}`,async()=>{
 const h=await harness();await h.app.showStemCreation();h.input('stem-profile','graph-constant-tempo-v3');h.input('stem-bpm','128');
 const receive=h.app.capturePreparedHandoff('stems',{profile:'mono48k-four-bar-constant-tempo/v1',bpm:128,frames:360000});
 if(stale==='bpm')h.input('stem-bpm','150');if(stale==='profile')h.input('stem-profile','graph-v3');
 if(stale==='close-reopen'){h.click('cancel-stem-create');await h.app.showStemCreation();}
 if(stale==='session')h.app.setSession(session({id:'other'}));
 await assert.rejects(receive(new File(['derived'],'prepared.wav'),()=>true));assert.equal(h.app.getTray().length,0);assert.equal(h.posts().length,0);
});

function batchPreview(h, mode = 'ordered-empty') { h.input('stem-batch-mode', mode); h.click('preview-stem-batch'); }
function batchApply(h) { h.element('stem-batch-ack').checked = true; h.element('stem-batch-ack').emit('change'); h.click('apply-stem-batch'); }
const assignedIds = h => Array.from(h.app.getSlots(), slot => slot.source?.id || null);
const batchText = h => h.element('stem-batch-summary').textContent + '\n' + h.element('stem-batch-preview-list').children.map(row => row.textContent).join('\n');

test('batch mapping requires an explicit strategy and acknowledged preview, then applies reordered 16 entries once', async () => {
  const h = await harness(); const files = await tray(h, 16);
  h.click('preview-stem-batch'); assert.match(h.element('stem-create-error').textContent, /明确选择/);
  assert.equal(h.element('stem-batch-review').hidden, true);
  h.click('stem-tray-1-later'); assert.deepEqual(Array.from(h.app.getTray(), s => s.id), ['2','1',...Array.from({length:14},(_,i)=>String(i+3))]);
  batchPreview(h); assert.equal(h.app.getSlots().some(slot => slot.file), false); assert.equal(h.posts().length, 0);
  assert.match(batchText(h), /场景 1「scene1」\/ 音源 1「stem1」 ← #2/);
  h.click('apply-stem-batch'); assert.equal(h.app.getSlots().some(slot => slot.file), false);
  batchApply(h); assert.equal(h.app.getSlots()[0].file, files[1]); assert.equal(h.element('stem-1-1-license').value, 'Explicit original declaration 2');
  assert.equal(h.element('undo-stem-batch').disabled, false, 'undo binding is captured after linked declaration rendering');
  const applied = assignedIds(h); batchApply(h); assert.deepEqual(assignedIds(h), applied); assert.equal(h.posts().length, 0);
  assert.equal(h.element('stem-batch-review').hidden, true); assert.equal(h.element('stem-batch-ack').checked, false);
  h.click('undo-stem-batch'); assert.ok(assignedIds(h).every(id => id === null)); assert.equal(h.element('stem-1-1-license').value, '');
  h.click('undo-stem-batch'); assert.ok(assignedIds(h).every(id => id === null));
});

for (const [profile, bpm] of [['graph-v3',null],['graph-cue-v3',null],...[120,125,128,144,150].map(b=>['graph-constant-tempo-v3',b])]) {
  test(`batch four-source reuse feeds exact existing 16-source preflight envelope for ${profile}/${bpm}`, async () => {
    const h = await harness(); const files = await tray(h, 4);
    h.input('stem-profile',profile); if (bpm) h.input('stem-bpm',String(bpm));
    batchPreview(h,'repeat-four'); assert.match(batchText(h),/此条目合计 4 槽复用/); assert.equal(h.posts().length,0);
    batchApply(h); assert.deepEqual(assignedIds(h),Array.from({length:16},(_,i)=>String(i%4+1)));
    respond(h); await h.check(); assert.equal(h.posts().length,1);
    const {bytes,manifest}=envelope(h.posts()[0]); assert.equal(manifest.profile,profile); assert.equal(manifest.bpm,bpm||undefined);
    assert.equal(parseStemUpload(bytes).sources.length,16);
    for(let i=0;i<16;i++) { const stem=manifest.scenes[Math.floor(i/4)].stems[i%4];assert.equal(stem.filename,files[i%4].name);assert.equal(stem.license,`Explicit original declaration ${i%4+1}`); }
  });
}

test('partial batch preserves existing manual and tray slots; undo restores only original empty-slot declarations',async()=>{
  const h=await harness();const files=await tray(h,4);const manual=wav(99);
  h.file('stem-1-1-file',manual);h.input('stem-1-1-license','Manual-only declaration');h.input('stem-2-2-source','3');
  h.input('stem-1-2-license','Explicit original declaration 2');
  batchPreview(h,'repeat-four');assert.match(batchText(h),/填写 14 个空槽，保留 2 个已有槽/);batchApply(h);
  assert.equal(h.app.getSlots()[0].file,manual);assert.equal(h.element('stem-1-1-license').value,'Manual-only declaration');
  assert.equal(h.app.getSlots()[5].file,files[2]);assert.equal(h.element('stem-2-2-license').value,'Explicit original declaration 3');
  h.click('undo-stem-batch');assert.equal(h.app.getSlots().filter(s=>s.file).length,2);assert.equal(h.element('stem-1-2-license').value,'Explicit original declaration 2');assert.equal(h.element('stem-1-3-license').value,'');
});

test('batch rejects differing existing declarations atomically and allows identical declarations unchanged',async()=>{
  const h=await harness();await tray(h,16);h.input('stem-4-4-license','Do not overwrite');batchPreview(h);
  assert.match(h.element('stem-create-error').textContent,/已有不同的授权声明/);batchApply(h);assert.ok(assignedIds(h).every(id=>id===null));assert.equal(h.element('stem-4-4-license').value,'Do not overwrite');
  h.input('stem-4-4-license','Explicit original declaration 16');batchPreview(h);batchApply(h);assert.equal(h.element('stem-4-4-license').value,'Explicit original declaration 16');
});

for(const change of ['order','file','declaration','name','scene','project','profile','bpm','clear','manual','mode','cancel'])test(`batch preview invalidates after ${change}`,async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');h.element('stem-batch-ack').checked=true;
 if(change==='order')h.click('stem-tray-1-later');if(change==='file')h.file('stem-tray-files',wav(88));if(change==='declaration')h.input('stem-tray-1-license','Changed');
 if(change==='name')h.input('stem-1-1-name','Changed');if(change==='scene')h.input('stem-scene-1','Changed');if(change==='project')h.input('stem-project-name','Changed');
 if(change==='profile')h.input('stem-profile','graph-cue-v3');if(change==='bpm')h.input('stem-bpm','128');if(change==='clear')h.click('clear-stem-tray');
 if(change==='manual')h.file('stem-1-1-file',wav(78));if(change==='mode')h.input('stem-batch-mode','ordered-empty');if(change==='cancel')h.click('cancel-stem-create');
 h.click('apply-stem-batch');assert.ok(assignedIds(h).every(id=>id===null));assert.equal(h.element('stem-batch-review').hidden,true);assert.equal(h.element('stem-batch-ack').checked,false);assert.equal(h.posts().length,0);
});

for(const change of ['license','manual','order','modal','session'])test(`last batch undo expires after ${change}`,async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');batchApply(h);assert.equal(h.element('undo-stem-batch').disabled,false);
 if(change==='license')h.input('stem-tray-1-license','New');if(change==='manual')h.click('stem-1-1-clear');if(change==='order')h.click('stem-tray-1-later');if(change==='modal')h.click('cancel-stem-create');if(change==='session')h.app.setSession(session());
 const expected=assignedIds(h);h.click('undo-stem-batch');assert.deepEqual(assignedIds(h),expected);assert.equal(h.element('undo-stem-batch').disabled,true);
});

test('same filename and bytes remain four independent ordered entries with distinct declarations',async()=>{
 const h=await harness();const one=wav(2);await tray(h,4,[one,one,one,one]);batchPreview(h,'repeat-four');batchApply(h);
 assert.equal(h.app.getTray().length,4);assert.deepEqual(assignedIds(h),Array.from({length:16},(_,i)=>String(i%4+1)));
 for(let i=0;i<16;i++)assert.equal(h.element(`${slotId(i)}-license`).value,`Explicit original declaration ${i%4+1}`);
});

test('batch counts, declaration and expanded size guards reject without reads or partial assignment',async()=>{
 for(const kind of ['empty','three','fifteen','license','budget']){const h=await harness();const count=kind==='empty'?0:kind==='three'?3:kind==='fifteen'?15:4;
 await tray(h,count,Array.from({length:count},(_,i)=>wav(i,{size:kind==='budget'?2*1024*1024:44,arrayBuffer:async()=>{throw Error('Batch must not read bytes');}})));
 if(kind==='license')h.input('stem-tray-4-license','');batchPreview(h,kind==='fifteen'?'ordered-empty':'repeat-four');batchApply(h);assert.ok(assignedIds(h).every(id=>id===null));assert.equal(h.posts().length,0);}
});

test('busy, unknown pending and refreshed recovery never batch-assign or reorder files',async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');h.app.busy(true);batchApply(h);h.click('stem-tray-1-later');assert.ok(assignedIds(h).every(id=>id===null));assert.equal(h.app.getTray()[0].id,'1');h.app.busy(false);
 batchPreview(h,'repeat-four');batchApply(h);await h.check();assert.ok(h.app.getPending());h.click('stem-1-1-clear');batchPreview(h,'repeat-four');batchApply(h);assert.equal(h.app.getSlots()[0].file,undefined);assert.equal(h.element('preview-stem-batch').disabled,true);
 const recovered=await harness({stored:[...h.values]});await recovered.app.showStemCreation();recovered.file('stem-tray-files',Array.from({length:4},(_,i)=>wav(i)));batchPreview(recovered,'repeat-four');batchApply(recovered);assert.ok(assignedIds(recovered).every(id=>id===null));assert.equal(recovered.posts().length,0);
});


test('unknown recovery identity blocks batch preview, apply and undo until identity is verified',async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');h.element('stem-batch-ack').checked=true;
 h.app.forgetRecovery();h.app.render();h.click('apply-stem-batch');assert.ok(assignedIds(h).every(id=>id===null));assert.equal(h.element('apply-stem-batch').disabled,true);assert.equal(h.element('preview-stem-batch').disabled,true);assert.equal(h.posts().length,0);
});
test('batch status clears after selection and modal changes; drafting common license invalidates confirmation',async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');h.input('stem-license-all','New draft only');assert.equal(h.element('stem-batch-review').hidden,true);assert.equal(h.app.getTray()[0].license,'Explicit original declaration 1');
 batchPreview(h,'repeat-four');batchApply(h);assert.match(h.element('stem-batch-status').textContent,/已分配/);h.click('clear-stem-files');assert.equal(h.element('stem-batch-status').textContent,'');
});

for(const guard of ['warning','active','disk'])test(`batch blocks ${guard} recovery state without a local pending pointer`,async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');h.element('stem-batch-ack').checked=true;
 h.recoveryWith(async()=>ok({scope:'current-server',instanceId:'launch',sessions:[],warnings:guard==='warning'?[{operationId:'unknown',kind:'create',reasons:['publication_unknown']}]:[],active:guard==='active'?{id:'active',kind:'create'}:null,...(guard==='disk'?{diskRecovery:{status:'blocked',candidates:[],issues:[]}}:{})}));
 await h.app.refreshRecovery();h.click('apply-stem-batch');assert.ok(assignedIds(h).every(id=>id===null));assert.equal(h.element('preview-stem-batch').disabled,true);assert.equal(h.posts().length,0);
});
test('batch undo is blocked on unknown identity and resumes only after same service is verified',async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');batchApply(h);const before=assignedIds(h);h.app.forgetRecovery();h.app.render();h.click('undo-stem-batch');assert.deepEqual(assignedIds(h),before);assert.equal(h.element('undo-stem-batch').disabled,true);
 await h.app.refreshRecovery();h.app.render();h.click('undo-stem-batch');assert.ok(assignedIds(h).every(id=>id===null));
});
test('Escape/reopen and changed session invalidate batch review and success feedback',async()=>{
 const h=await harness();await tray(h,4);batchPreview(h,'repeat-four');h.app.setSession(session());h.click('apply-stem-batch');assert.ok(assignedIds(h).every(id=>id===null));h.click('cancel-stem-create');await h.app.showStemCreation();batchPreview(h,'repeat-four');batchApply(h);
 h.element('stem-create-dialog').escape();await h.app.showStemCreation();assert.equal(h.element('stem-batch-review').hidden,true);assert.equal(h.element('stem-batch-status').textContent,'');assert.equal(h.element('undo-stem-batch').disabled,true);
});
test('batch rejects an incompatible retained prepared target rather than assigning any source',async()=>{
 const h=await harness();await h.app.showStemCreation();const file=new File(['derived'],'prepared.wav');await h.app.capturePreparedHandoff('stems',{profile:'mono48k-eight-second/v1',frames:384000})(file,()=>true);
 h.file('stem-tray-files',[wav(1),wav(2),wav(3)]);for(let i=1;i<=4;i++)h.input(`stem-tray-${i}-license`,'Explicit license');h.input('stem-profile','graph-constant-tempo-v3');h.input('stem-bpm','128');batchPreview(h,'repeat-four');batchApply(h);assert.ok(assignedIds(h).every(id=>id===null));assert.match(h.element('stem-create-error').textContent,/准备结果/);
});

for (const bpm of [120,125,128,144,150]) test(`constant ${bpm} intake guidance describes capability-gated editing and copies`,async()=>{
  const h=await harness({capabilities:{graphCheckpointV3:false,graphMediaUpdateV3:false}});
  await h.app.showStemCreation();h.input('stem-profile','graph-constant-tempo-v3');h.input('stem-bpm',String(bpm));
  const text=h.element('stem-profile-hint').textContent;
  for(const phrase of ['创建后不可更改','本机工具明确启用对应能力','图与配器','布局','初始状态','音源更新或继续编辑副本','实际入口以服务与项目能力为准','不支持可变速度、Cue、Stinger、固定侧链或 Live'])assert.ok(text.includes(phrase),phrase);
  assert.doesNotMatch(text,/暂不支持结构|暂不支持.*音源更新/);
  assert.equal(h.element('checkpoint-project').disabled,true);
  assert.equal(h.element('media-update-project').disabled,true);
  assert.equal(h.requests.filter(r=>r.options?.method==='POST').length,0);
});
