import {waitForUi,digestForUiTest,controlledDigestGate} from './ui-async-test-support.mjs';
// Production controller in a DOM/network intent harness. These tests do not
// qualify browser layout, real native conversion, playback, or local saving.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { createHash, webcrypto } from 'node:crypto';
import { constantTempoFacts } from '../constant_tempo.ts';
import { preparationTarget, parsePreparationStart, preparationEnvelope, WAV_PREPARATION_STORAGE } from '../web/wav_preparation.ts';

const html = await readFile(new URL('../web/index.html', import.meta.url), 'utf8');
const source = stripTypeScriptTypes(await readFile(new URL('../web/wav_preparation.ts', import.meta.url), 'utf8'), { mode: 'strip' }).replace(/^export /gm, '');
class Element {
  constructor(tag = 'div') { this.tag = tag; this.children = []; this.events = new Map(); this.attributes = new Map(); this.value = ''; this.files = []; this.checked = false; this.hidden = false; this.disabled = false; this.open = false; this.textContent = ''; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; }
  addEventListener(type, handler) { const list = this.events.get(type) || []; list.push(handler); this.events.set(type, list); }
  emit(type, extra = {}) { for (const fn of this.events.get(type) || []) fn({ type, target: this, preventDefault() {}, ...extra }); }
  setAttribute(key, value) { this.attributes.set(key, value); }
  showModal() { assert.equal(this.open, false); this.open = true; }
  close() { if (!this.open) return; this.open = false; this.emit('close'); }
  focus() { this.focused = true; }
  click() { this.clicked = true; this.emit('click'); }
}
const sha = data => createHash('sha256').update(data).digest('hex');
const ok = value => ({ ok: true, json: async () => value });
const rejected = (status = 503, code = 'unavailable') => ({ ok: false, status, json: async () => ({ error: { code, message: 'Rejected by service.' } }) });
const settle = () => new Promise(resolve => setTimeout(resolve, 0));
async function flush() { for (let i = 0; i < 12; i++) await settle(); }
function deferred() { let resolve, reject; const promise = new Promise((done, fail) => { resolve = done; reject = fail; }); return { promise, resolve, reject }; }
async function until(predicate) { for (let i = 0; i < 200; i++) { if (predicate()) return; await settle(); } assert.fail('Expected UI state was not reached.'); }
function wav(overrides = {}) { const bytes = Uint8Array.from({ length: 44 }, (_, i) => i); return { name: 'original.wav', size: bytes.length, arrayBuffer: async () => bytes.buffer, ...overrides }; }
function harness({ stored, context = {}, digest, captureHandoff, storageWriteFails = false, witnessEvents = null } = {}) {
  const elements = new Map();
  for (const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g)) {
    const element = new Element(match[1]); element.value = /value="([^"]*)"/.exec(match[0])?.[1] || ''; element.disabled = /\bdisabled\b/.test(match[0]);
    element.hidden = /\bhidden\b/.test(match[0]); elements.set(match[2], element);
  }
  elements.get('wav-preparation-target').value = 'legacy';
  const ctx = { token: 'test', capable: true, connected: true, instanceId: 'instance-1', sessionEpoch: 0, busy: false, active: null, ...context };
  const values = new Map(stored ? [[WAV_PREPARATION_STORAGE, stored]] : []), requests = [], window = new Element(), urls = [], revoked = [];
  let handler = () => rejected(), requestId = 0, refreshCount = 0, changes = 0;
  class LocalURL extends URL { static createObjectURL() { const url = `blob:verified-${urls.length}`; urls.push(url); return url; } static revokeObjectURL(url) { revoked.push(url); } }
  const env = vm.createContext({ TextEncoder, TextDecoder, AbortController, Blob, File, Response, URL: LocalURL, console,
    crypto: { randomUUID: () => `request-${++requestId}`, subtle: { digest: digest || digestForUiTest } },
    document: { getElementById: id => elements.get(id), createElement: tag => new Element(tag) },
    sessionStorage: { getItem: key => values.get(key) || null, setItem: (key, value) => { if (storageWriteFails) throw new Error('Quota denied'); values.set(key, value); witnessEvents?.push({event:'storage-set',key,value}); } },
    window: { addEventListener: (...args) => window.addEventListener(...args), setTimeout },
    fetch: async (url, options) => { requests.push({ url, options }); witnessEvents?.push({event:'fetch',url,method:options?.method}); return handler(url, options); },
    options: { captureHandoff, context: () => ctx, changed: () => { changes++; }, refresh: async () => { refreshCount++; } },
  });
  vm.runInContext(`${source}\nglobalThis.controller = mountWavPreparation(options);`, env);
  return { controller: env.controller, ctx, requests, values, urls, revoked,
    element: id => elements.get(id), input(id, value) { const e = elements.get(id); e.value = value; e.emit('input'); },
    choose(value = wav()) { const e = elements.get('wav-preparation-file'); e.files = value ? [value] : []; e.emit('change'); },
    ack(value = true) { const e = elements.get('wav-preparation-ack'); e.checked = value; e.emit('change'); },
    click: id => elements.get(id).emit('click'), submit: () => elements.get('wav-preparation-form').emit('submit'),
    emitWindow: type => window.emit(type), fetchWith: next => { handler = next; },
    posts: () => requests.filter(r => r.options?.method === 'POST'),
    saved: () => JSON.parse(values.get(WAV_PREPARATION_STORAGE)), message: () => elements.get('wav-preparation-message').textContent,
    refreshes: () => refreshCount, changes: () => changes,
  };
}
function fill(h, start = '1.000') { h.click('open-wav-preparation'); h.choose(); h.input('wav-preparation-license', 'My original recording.'); h.input('wav-preparation-start', start); h.ack(); }
function envelope(post) { const bytes = Buffer.from(post.options.body), size = bytes.readUInt32LE(8); return { bytes, requestJson: bytes.subarray(12, 12 + size).toString(), request: JSON.parse(bytes.subarray(12, 12 + size).toString()), original: bytes.subarray(12 + size) }; }
function resultFor(h, { restored = false, request, change = () => {} } = {}) {
  const p = h.saved(), r = request || JSON.parse(p.requestJson), frames = ({120:384000,125:368640,128:360000,144:320000,150:307200})[r.bpm] || 384000, derived = new Uint8Array(44 + 2 * frames), end = r.start_frame_48k + frames;
  const manifest = {
    schema: r.bpm === undefined ? 'bugu.sme.wav-preparation-manifest/v1' : 'bugu.sme.wav-preparation-manifest/constant-tempo-v1', request: r, request_sha256: sha(p.requestJson || JSON.stringify(r)), request_bytes: Buffer.byteLength(p.requestJson || JSON.stringify(r)),
    original: { filename: r.filename, license: r.license, rights_verified: false, bytes: r.original_bytes, sha256: r.original_sha256, container: 'riff-wave-le', encoding: 'ieee_float', bits_per_sample: 32, valid_bits_per_sample: 32, sample_rate_hz: 96000, channels: 2, channel_mask: 3, frames: 1152000, fact_present: true, metadata_policy: 'fmt_data_optional_exact_fact_only/v1' },
    normalized: { sample_rate_hz: 48000, channels: 2, channel_mask: 3, frames: 576000, samples: 1152000, interleaved_f32le_sha256: 'b'.repeat(64), src_algorithm: 'SBC1', src_version: 1, src_kernel_sha256: 'c'.repeat(64), src_bypass: false },
    selection: { start_frame: r.start_frame_48k, end_frame: end, frames, excluded_prefix: { start_frame: 0, end_frame: r.start_frame_48k, frames: r.start_frame_48k }, excluded_suffix: { start_frame: end, end_frame: 576000, frames: 576000 - end }, channel_operation: 'stereo_mean_f64_then_f32/v1', mono_f32le_sha256: 'd'.repeat(64) },
    prepared: { filename: 'prepared.wav', bytes: derived.length, sha256: sha(derived), sample_rate_hz: 48000, channels: 1, channel_mask: 4, frames, bits_per_sample: 16, quantization: r.quantization },
    scope: { lossless: false, original_retained_separately: true, preparation_provenance: 'separate_package_not_project_portable_zip', musical_quality_gates_passed: false },
  };
  const value = { recoveryScope: 'original-owner-only', restoreHandles: 'current-server-only', schema: 'bugu.sme.web-wav-preparation/v1', id: 'preparation-1', request: r, nativeManifest: manifest, restored,
    downloads: Object.fromEntries(['original', 'derived', 'manifest', 'package'].map(role => [role, {
      url: `/api/audio/preparations/preparation-1/${role}`, sha256: role === 'original' ? r.original_sha256 : role === 'derived' ? sha(derived) : 'e'.repeat(64),
      bytes: role === 'original' ? r.original_bytes : role === 'derived' ? derived.length : 100,
      filename: role === 'derived' ? 'prepared.wav' : role === 'original' ? 'original.wav' : role === 'manifest' ? 'manifest.json' : 'preparation.zip', mediaType: role === 'package' ? 'application/zip' : role === 'manifest' ? 'application/json' : 'audio/wav',
    }])) };
  change(value); return value;
}
function success(h, options = {}) { return { id: 'operation-1', kind: options.restored ? 'restore-preparation' : 'prepare-wav', status: 'succeeded', phase: 'complete', receiptStatus: 'persisted', wavPreparation: resultFor(h, options) }; }
function successful(h, options) { h.fetchWith(url => url === '/api/audio/prepare-wav' ? ok({ operationId: 'operation-1' }) : ok(success(h, options))); }
function contents(element) { return [element.textContent, ...element.children.map(contents)].join('\n'); }

for (const [input, frame] of [['0', 0], ['0.000', 0], ['0.001', 48], ['0.029', 1392], ['1.234', 59232], ['7.999', 383952], ['8.000', 384000]]) {
  test(`exact decimal ${input} is ${frame} frames`, () => assert.equal(parsePreparationStart(input), frame));
}
test('decimal parser rejects exponent, signs, extra precision, whitespace and out-of-range values', () => {
  for (const value of ['', '.1', '01.0', ' 1', '1 ', '-0', '+1', '1e0', '0x1', '1,2', '1.', '1.0000', '8.001', '99', 'Infinity', 'NaN']) assert.throws(() => parsePreparationStart(value), value);
});
test('envelope has exact fixed header, UTF-8 length, request bytes and original bytes', () => {
  const request = '{"name":"声"}', original = Uint8Array.from([1, 2, 3]); const bytes = Buffer.from(preparationEnvelope(request, original));
  assert.equal(bytes.subarray(0, 8).toString(), 'BUGUWAV1'); assert.equal(bytes.readUInt32LE(8), Buffer.byteLength(request));
  assert.equal(bytes.subarray(12, -3).toString(), request); assert.deepEqual([...bytes.subarray(-3)], [1, 2, 3]);
});
test('unchecked consent, separate capability and precise requested interval precede any native facts', () => {
  const h = harness(); fill(h, '0.029'); h.ack(false); h.submit(); assert.equal(h.posts().length, 0);
  assert.match(h.element('wav-preparation-window').textContent, /\[0\.029, 8\.029\).*\[1392, 385392\)/);
  assert.equal(h.element('wav-preparation-result').hidden, true); assert.equal(h.element('wav-preparation-ack').checked, false);
  const absent = harness({ context: { capable: false } }); fill(absent); absent.submit(); assert.equal(absent.posts().length, 0); assert.equal(absent.element('open-wav-preparation').disabled, true);
  assert.match(html, /44\.1 \/ 48 \/ 96 kHz/); assert.match(html, /反相内容可能抵消/); assert.match(html, /这不是无损转换/); assert.match(html, /项目便携包不会携带/);
});
test('duplicate clicks freeze one exact request, without JS decoder, audio storage or Content-Length override', async () => {
  const h = harness(); fill(h, '0.029'); h.submit(); h.submit(); await flush(); assert.equal(h.posts().length, 1);
  const post = h.posts()[0], parsed = envelope(post), saved = h.saved();
  assert.equal(post.url, '/api/audio/prepare-wav'); assert.equal(parsed.request.start_frame_48k, 1392); assert.equal(parsed.request.acknowledged, true);
  assert.equal(post.options.headers['X-Bugu-Archive-Sha256'], sha(parsed.bytes)); assert.equal(post.options.headers['X-Bugu-Archive-Bytes'], String(parsed.bytes.length));
  assert.equal(post.options.headers['Content-Length'], undefined); assert.equal(post.options.headers['X-Bugu-Instance-Id'], 'instance-1');
  assert.equal(saved.requestJson, parsed.requestJson); assert.equal(saved.envelopeSha256, sha(parsed.bytes)); assert.equal(saved.status, 'unknown');
  assert.equal(JSON.stringify(saved).includes('arrayBuffer'), false); assert.equal(JSON.stringify(saved).includes('base64'), false);
  assert.equal(h.controller.busy(), true); assert.match(h.message(), /不会自动重发/);
  assert.doesNotMatch(source, /AudioContext|decodeAudioData|OfflineAudioContext|stemAssignments|stemTray|setSession/);
});
test('uncertain retry preserves the original request ID, exact envelope and matching reselection', async () => {
  const h = harness(); fill(h); h.submit(); await flush(); const first = h.posts()[0];
  h.choose(wav({ arrayBuffer: async () => new Uint8Array(44).buffer })); assert.equal(h.element('wav-preparation-ack').checked, false); h.ack(); h.submit(); await flush();
  assert.equal(h.posts().length, 1); assert.match(h.message(), /不符/);
  h.choose(); h.ack(); h.submit(); await flush(); assert.equal(h.posts().length, 2);
  assert.deepEqual(h.posts()[1].options.headers, first.options.headers); assert.deepEqual(Buffer.from(h.posts()[1].options.body), Buffer.from(first.options.body));
});
test('refresh never reposts, requires same filename and bytes and retains frozen request identity', async () => {
  const initial = harness(); fill(initial); initial.submit(); await waitForUi(()=>initial.posts().length>0&&initial.message().includes('结果未确认'),'initial preparation request completion'); const saved = initial.values.get(WAV_PREPARATION_STORAGE);
  const h = harness({ stored: saved }); h.click('open-wav-preparation'); h.ack(); h.submit(); await flush(); assert.equal(h.posts().length, 0);
  h.choose(wav({ name: 'renamed.wav' })); h.ack(); h.submit(); await waitForUi(()=>h.message().includes('与原请求不符'),'renamed file rejection after digest'); assert.equal(h.posts().length, 0);
  h.choose(); h.ack(); h.submit(); await waitForUi(()=>h.posts().length>0&&h.message().includes('结果未确认'),'restored preparation identity check and POST'); assert.equal(h.posts().length, 1); assert.equal(h.saved().requestId, initial.saved().requestId);
  assert.equal(h.saved().requestJson, initial.saved().requestJson); assert.equal(h.saved().envelopeSha256, initial.saved().envelopeSha256);
});
test('stale instance preserves original metadata and refuses retry or old operation lookup', async () => {
  const initial = harness(); fill(initial); initial.submit(); await flush();
  for (const operationId of [null, 'operation-1']) {
    const stored = JSON.stringify({ ...initial.saved(), operationId }); const h = harness({ stored, context: { instanceId: 'another-instance' } });
    fill(h); h.submit(); h.click('check-wav-preparation'); await flush(); assert.equal(h.requests.length, 0); assert.match(h.message(), /不同/); assert.equal(h.values.get(WAV_PREPARATION_STORAGE), stored);
  }
});
test('file/parameter/declaration changes reset consent and result ownership', async () => {
  for (const action of ['file', 'license', 'start']) {
    const h = harness(); fill(h); successful(h); h.submit(); await until(() => !h.element('wav-preparation-result').hidden); assert.equal(h.element('wav-preparation-result').hidden, false);
    if (action === 'file') h.choose(); else h.input(`wav-preparation-${action}`, action === 'start' ? '2.000' : 'Another declaration.');
    assert.equal(h.element('wav-preparation-ack').checked, false); assert.equal(h.element('wav-preparation-result').hidden, true);
    h.submit(); await flush(); assert.equal(h.posts().length, 1, action);
  }
});
test('late file reads cannot post after close/reopen, input edit, session switch, back or pagehide', async () => {
  for (const action of ['close', 'license', 'start', 'file', 'session', 'popstate', 'pagehide']) {
    const h = harness(), read = deferred(); fill(h); h.choose(wav({ arrayBuffer: () => read.promise })); h.ack(); h.submit(); await settle();
    if (action === 'close') { h.click('close-wav-preparation'); h.click('open-wav-preparation'); }
    else if (action === 'session') { h.ctx.sessionEpoch++; h.controller.update(); }
    else if (action === 'file') h.choose();
    else if (['popstate', 'pagehide'].includes(action)) h.emitWindow(action);
    else h.input(`wav-preparation-${action}`, action === 'start' ? '2' : 'new declaration');
    read.resolve(await wav().arrayBuffer()); await flush(); assert.equal(h.posts().length, 0, action); assert.equal(h.element('wav-preparation-result').hidden, true);
  }
});
test('late hashing respects ownership and does not overwrite new form state', async () => {
  const hashing = deferred(); let calls = 0; const h = harness({ digest: (...args) => ++calls === 1 ? hashing.promise : webcrypto.subtle.digest(...args) });
  fill(h); h.submit(); await until(() => calls === 1); h.input('wav-preparation-start', '2.001'); hashing.resolve(new Uint8Array(32).buffer); await flush();
  assert.equal(h.posts().length, 0); assert.match(h.element('wav-preparation-window').textContent, /2\.001/); assert.equal(h.element('wav-preparation-ack').checked, false);
});
test('close during uncertain POST retains late operation identity but does not poll or show late result', async () => {
  const post = deferred(), h = harness(); fill(h); h.fetchWith(() => post.promise); h.submit(); await until(() => h.posts().length === 1);
  h.click('close-wav-preparation'); h.click('open-wav-preparation'); post.resolve(ok({ operationId: 'operation-1' })); await flush();
  assert.equal(h.saved().operationId, 'operation-1'); assert.equal(h.requests.length, 1); assert.equal(h.element('wav-preparation-result').hidden, true);
  h.fetchWith(() => ok(success(h))); h.click('check-wav-preparation'); await flush(); assert.equal(h.element('wav-preparation-result').hidden, false); assert.equal(h.posts().length, 1);
});
test('late operation polls cannot overwrite close/reopen, newer file, session or back navigation', async () => {
  for (const action of ['close', 'file', 'session', 'popstate']) {
    const h = harness(), poll = deferred(); fill(h); h.fetchWith(url => url === '/api/audio/prepare-wav' ? ok({ operationId: 'operation-1' }) : poll.promise); h.submit(); await until(() => h.requests.length === 2);
    const operation = success(h);
    if (action === 'close') { h.click('close-wav-preparation'); h.click('open-wav-preparation'); }
    else if (action === 'file') h.choose();
    else if (action === 'session') { h.ctx.sessionEpoch++; h.controller.update(); }
    else h.emitWindow('popstate');
    poll.resolve(ok(operation)); await flush(); assert.equal(h.element('wav-preparation-result').hidden, true, action); assert.equal(h.saved().status, 'running');
  }
});
test('invalid size/name/license/precision and multiple selections fail before upload', async () => {
  const bad = [() => wav({ size: 0 }), () => wav({ size: 16 * 1024 * 1024 + 1 }), () => wav({ name: '../audio.wav' }), () => wav({ name: 'a.mp3' }), () => wav({ name: 'x\0.wav' }), () => wav({ name: '声'.repeat(90) + '.wav' })];
  for (const make of bad) { const h = harness(); fill(h); h.choose(make()); h.ack(); h.submit(); await flush(); assert.equal(h.posts().length, 0); }
  for (const declaration of ['', 'a\nline', '声'.repeat(400)]) { const h = harness(); fill(h); h.input('wav-preparation-license', declaration); h.ack(); h.submit(); await flush(); assert.equal(h.posts().length, 0); }
  const h = harness(); fill(h); h.element('wav-preparation-file').files = [wav(), wav()]; h.submit(); await flush(); assert.equal(h.posts().length, 0);
});
test('definitive rejection releases preparation, conflicts preserve same pending identity', async () => {
  for (const [status, code, busy] of [[400, 'invalid_wav', false], [409, 'busy', true], [409, 'request_conflict', true], [409, 'preparation_instance_mismatch', true], [503, 'unavailable', true]]) {
    const h = harness(); fill(h); h.fetchWith(() => rejected(status, code)); h.submit(); await flush(); assert.equal(h.controller.busy(), busy, code); assert.equal(h.saved().requestId, 'request-1');
  }
});
test('native result presents distinct complete original facts, actual ranges and four download roles', async () => {
  const h = harness(); fill(h); const tray = h.element('stem-project-name'); tray.value = 'Untouched'; successful(h); h.submit(); await flush();
  const panel = h.element('wav-preparation-result'), text = contents(panel), links = panel.children.filter(e => e.tag === 'a');
  assert.equal(panel.hidden, false); assert.match(text, /96000 Hz.*双声道 FL\+FR/); assert.match(text, /12\.000000 秒/); assert.match(text, /1152000 源帧/);
  assert.match(text, /\[48000, 432000\)/); assert.match(text, /\[0, 48000\)/); assert.match(text, /\[432000, 576000\)/);
  assert.match(text, /prepared\.wav.*48000 Hz.*PCM16.*384000/); assert.equal(links.length, 4); assert.deepEqual(links.map(x => x.href.split('/').at(-1)), ['original', 'derived', 'manifest', 'package']);
  assert.match(links[2].textContent, /原生转换/); assert.match(links[3].textContent, /原始文件 \+ 转换证据/); assert.equal(tray.value, 'Untouched');
  assert.equal(h.requests.some(r => /sessions|projects|artifacts/.test(r.url)), false); assert.match(h.message(), /尚未保存/); assert.equal(h.controller.busy(), false);
});
test('wrong result ownership, output fields, download URL, receipt and operation kind never show success', async () => {
  const changes = [v => { v.request = { ...v.request, license: 'other' }; }, v => { v.nativeManifest.selection.start_frame = 0; }, v => { v.downloads.derived.url = 'https://example.invalid/file'; }, v => { v.nativeManifest.original.frames = 1; }, v => { v.nativeManifest.prepared.filename = 'derived.wav'; }, v => { v.restored = true; }];
  for (const change of changes) { const h = harness(); fill(h); successful(h, { change }); h.submit(); await flush(); assert.equal(h.element('wav-preparation-result').hidden, true); assert.equal(h.controller.busy(), true); }
  for (const change of [o => { o.id = 'other'; }, o => { o.kind = 'create'; }, o => { o.receiptStatus = 'unconfirmed'; }]) {
    const h = harness(); fill(h); h.fetchWith(url => { if (url === '/api/audio/prepare-wav') return ok({ operationId: 'operation-1' }); const operation = success(h); change(operation); return ok(operation); }); h.submit(); await flush(); assert.equal(h.element('wav-preparation-result').hidden, true);
  }
});
test('authenticated bounded download verifies bytes and never claims local save', async () => {
  const h = harness(); fill(h); successful(h); h.submit(); await flush();
  h.fetchWith(() => new Response(new Uint8Array(768044), { headers: { 'Content-Length': '768044' } }));
  h.element('wav-preparation-result').children.find(e => e.tag === 'a' && e.href.endsWith('/derived')).click(); await flush();
  assert.equal(h.urls.length, 1); assert.equal(h.requests.at(-1).options.headers['X-Bugu-Token'], 'test'); assert.match(h.message(), /不代表文件已保存/);
  h.input('wav-preparation-start', '2'); assert.deepEqual(h.revoked, h.urls);
});
test('download hash mismatch and late close produce no local blob download', async () => {
  for (const late of [false, true]) {
    const h = harness(), downloading = deferred(); fill(h); successful(h); h.submit(); await flush();
    h.fetchWith(() => late ? downloading.promise : new Response(new Uint8Array(768044).fill(1)));
    h.element('wav-preparation-result').children.find(e => e.tag === 'a' && e.href.endsWith('/derived')).click();
    if (late) { h.click('close-wav-preparation'); downloading.resolve(new Response(new Uint8Array(768044))); }
    await flush(); assert.equal(h.urls.length, 0);
  }
});
test('stopped-owner recovery is explicit, separate and uses frozen candidate/fingerprint/instance', async () => {
  const candidate = { id: 'candidate-1', filename: 'old.wav', blocked: false, originalSha256: 'a'.repeat(64), preparedSha256: 'b'.repeat(64) };
  const h = harness({ context: { catalog: { status: 'available', fingerprint: 'c'.repeat(64), preparations: [candidate] } } });
  h.click('open-wav-preparation'); assert.equal(h.posts().length, 0);
  const button = h.element('wav-preparation-recovery').children.find(e => e.tag === 'button'); assert.match(button.textContent, /恢复预处理/); button.click(); button.click(); await flush();
  assert.equal(h.posts().length, 1); assert.equal(h.posts()[0].url, '/api/recovery/preparations/restore');
  assert.deepEqual(JSON.parse(h.posts()[0].options.body), { candidateId: 'candidate-1', catalogFingerprint: 'c'.repeat(64), requestId: 'request-1', instanceId: 'instance-1' });
  assert.equal(h.saved().kind, 'restore-preparation'); assert.equal(h.saved().requestJson, null); assert.equal(h.element('retry-wav-preparation-restore').hidden, false);
  h.click('retry-wav-preparation-restore'); await flush(); assert.equal(h.posts().length, 2); assert.equal(h.posts()[0].options.body, h.posts()[1].options.body);
  const fresh = harness({ stored: h.values.get(WAV_PREPARATION_STORAGE), context: h.ctx }); fresh.click('open-wav-preparation'); assert.equal(fresh.posts().length, 0); fresh.click('retry-wav-preparation-restore'); await flush(); assert.equal(fresh.posts()[0].options.body, h.posts()[0].options.body);
});
test('blocked, retargeted or busy recovery candidate cannot start', async () => {
  for (const reason of ['blocked', 'fingerprint', 'busy', 'status']) {
    const candidate = { id: 'candidate-1', filename: 'old.wav', blocked: false, originalSha256: 'a'.repeat(64), preparedSha256: 'b'.repeat(64) };
    const h = harness({ context: { catalog: { status: 'available', fingerprint: 'c'.repeat(64), preparations: [candidate] } } }); h.click('open-wav-preparation');
    const button = h.element('wav-preparation-recovery').children.find(e => e.tag === 'button');
    if (reason === 'blocked') candidate.blocked = true; else if (reason === 'fingerprint') h.ctx.catalog.fingerprint = 'd'.repeat(64); else if (reason === 'busy') h.ctx.busy = true; else h.ctx.catalog.status = 'blocked';
    button.click(); await flush(); assert.equal(h.posts().length, 0, reason);
  }
});
test('known operation after refresh is read only until explicit inspect, not auto-reposted', async () => {
  const h = harness(); fill(h); successful(h); h.submit(); await flush();
  const fresh = harness({ stored: h.values.get(WAV_PREPARATION_STORAGE) }); fresh.click('open-wav-preparation'); assert.equal(fresh.requests.length, 0);
  fresh.fetchWith(() => ok(success(fresh))); fresh.click('check-wav-preparation'); await flush(); assert.equal(fresh.posts().length, 0); assert.equal(fresh.requests[0].url, '/api/operations/operation-1'); assert.equal(fresh.element('wav-preparation-result').hidden, false);
});
test('malformed stored metadata cannot authorize a new request', async () => { const h = harness({ stored: '{"audio":"untrusted"}' }); fill(h); h.submit(); await flush(); assert.equal(h.posts().length, 0); assert.equal(h.values.get(WAV_PREPARATION_STORAGE), '{"audio":"untrusted"}'); });


test('same-instance unknown request may explicitly retry for deduplication even when recovery reports an active operation', async () => {
  const h = harness(); fill(h); h.submit(); await flush(); const original = h.saved();
  h.ctx.active = { id: 'unknown-active-id', kind: 'prepare-wav' }; h.controller.update();
  h.submit(); await flush(); assert.equal(h.posts().length, 2); assert.equal(h.saved().requestId, original.requestId);
  assert.equal(h.posts()[0].options.headers['X-Bugu-Archive-Sha256'], h.posts()[1].options.headers['X-Bugu-Archive-Sha256']);
});

test('stale-instance pointer permits independent work and explicit recovery while retaining its old metadata', async () => {
  const original = harness(); fill(original); original.submit();
  await waitForUi(()=>original.values.has(WAV_PREPARATION_STORAGE)&&original.posts().length===1&&/结果未确认/.test(original.message()),'original pointer persisted and initial POST returned unknown');
  const originalPointer=original.values.get(WAV_PREPARATION_STORAGE);
  assert.equal(JSON.parse(originalPointer).status,'unknown');
  const candidate = { id: 'candidate-1', filename: 'old.wav', blocked: false, originalSha256: 'a'.repeat(64), preparedSha256: 'b'.repeat(64) };
  const h = harness({ stored: originalPointer, context: { instanceId: 'instance-2', catalog: { status: 'available', fingerprint: 'c'.repeat(64), preparations: [candidate] } } });
  assert.equal(h.controller.busy(), false); h.click('open-wav-preparation');
  const button = h.element('wav-preparation-recovery').children.find(e => e.tag === 'button'); assert.equal(button.disabled, false); button.click(); await flush();
  assert.equal(h.posts().length, 1); assert.equal(h.saved().kind, 'restore-preparation'); assert.equal(h.saved().instanceId, 'instance-2');
  assert.equal(h.values.get(`${WAV_PREPARATION_STORAGE}.retained.instance-1.request-1`), originalPointer);
});

test('storage refusal blocks first POST rather than pretending unknown identity survives refresh', async () => {
  const h = harness({ storageWriteFails: true }); fill(h); h.submit(); await flush();
  assert.equal(h.posts().length, 0); assert.match(h.message(), /无法保留固定请求记录/); assert.equal(h.controller.busy(), false);
});

test('delayed input digest outlives fixed tick flush without posting or duplicating the request', async () => {
  // Controlled witness for the aggregate's 0-POST observation: a fixed number
  // of event-loop turns does not await WebCrypto. No production deadline changes.
  const gate = deferred(); let digests = 0;
  const h = harness({ digest: async (...args) => { if (++digests === 1) await gate.promise; return webcrypto.subtle.digest(...args); } });
  fill(h); successful(h); h.submit(); await flush(); h.submit(); await flush();
  assert.equal(h.posts().length, 0); assert.equal(h.controller.busy(), true);
  gate.resolve(); await until(() => !h.element('wav-preparation-result').hidden);
  assert.equal(h.posts().length, 1); assert.equal(h.controller.busy(), false);
  h.submit(); await flush(); assert.equal(h.posts().length, 1);
});

test('successful result blocks a second identical click until input changes and consent is renewed', async () => {
  const h = harness(); fill(h); successful(h); h.submit(); await until(() => !h.element('wav-preparation-result').hidden); h.submit(); await flush(); assert.equal(h.posts().length, 1);
  h.input('wav-preparation-start', '1.001'); assert.equal(h.element('wav-preparation-ack').checked, false); h.ack(); h.submit(); await until(() => h.posts().length === 2 && !h.element('wav-preparation-result').hidden); assert.equal(h.posts().length, 2);
});

test('actual native 44.1k stereo manifest restores with its exact non-millisecond frame window', async () => {
  // Frozen native example from sme-wav-prepare-v1 SHA256
  // 6432920104afbdc02a0c291e67ade23f0429e844164eedd505fe14549a713ac8.
  // The sample was generated independently; this is renderer evidence, not
  // execution of the native tool or a substitute for its integration suite.
  const raw = await readFile(new URL('./fixtures/wav-preparation-native-manifest.json', import.meta.url));
  const manifest = JSON.parse(raw), r = manifest.request;
  const candidate = { id: 'native-candidate', filename: r.filename, blocked: false, originalSha256: r.original_sha256, preparedSha256: manifest.prepared.sha256 };
  const h = harness({ context: { catalog: { status: 'available', fingerprint: 'c'.repeat(64), preparations: [candidate] } } });
  const result = { schema: 'bugu.sme.web-wav-preparation/v1', id: 'native-preparation', recoveryScope: 'original-owner-only', restoreHandles: 'current-server-only', restored: true, request: r, nativeManifest: manifest,
    downloads: Object.fromEntries(['original', 'derived', 'manifest', 'package'].map(role => [role, {
      url: `/api/audio/preparations/native-preparation/${role}`, filename: role === 'derived' ? 'prepared.wav' : role === 'original' ? r.filename : role === 'manifest' ? 'manifest.json' : 'preparation.zip',
      sha256: role === 'original' ? r.original_sha256 : role === 'derived' ? manifest.prepared.sha256 : role === 'manifest' ? sha(raw) : 'd'.repeat(64),
      bytes: role === 'original' ? r.original_bytes : role === 'derived' ? manifest.prepared.bytes : role === 'manifest' ? raw.length : 100,
      mediaType: role === 'package' ? 'application/zip' : role === 'manifest' ? 'application/json' : 'audio/wav',
    }])) };
  h.fetchWith(url => url === '/api/recovery/preparations/restore' ? ok({ operationId: 'operation-1' }) : ok({ id: 'operation-1', kind: 'restore-preparation', status: 'succeeded', receiptStatus: 'persisted', wavPreparation: result }));
  h.click('open-wav-preparation'); h.element('wav-preparation-recovery').children.find(e => e.tag === 'button').click(); await flush();
  const panel = h.element('wav-preparation-result'), text = contents(panel);
  assert.equal(panel.hidden, false); assert.match(text, /44100 Hz.*双声道 FL\+FR/); assert.match(text, /396900 源帧/); assert.match(text, /9\.000000 秒/);
  assert.match(text, /\[12345, 396345\)/); assert.match(text, /12345\/48000/); assert.match(text, /\[396345, 432000\)/);
  assert.match(text, /首次完成预处理的原服务工作目录/); assert.match(text, /仅当前服务有效/); assert.equal(h.saved().status, 'succeeded');
});


test('queued close event cannot reset a newly reopened modal or reclaim focus', () => {
  const h = harness(); fill(h); const dialog = h.element('wav-preparation-dialog');
  dialog.close = function () { this.open = false; };
  h.click('close-wav-preparation'); h.click('open-wav-preparation'); h.input('wav-preparation-license', 'New view declaration.'); h.ack();
  dialog.emit('close');
  assert.equal(dialog.open, true); assert.equal(h.element('wav-preparation-ack').checked, true); assert.equal(h.element('wav-preparation-license').value, 'New view declaration.');
  assert.notEqual(h.element('open-wav-preparation').focused, true);
});


test('native request object key order is semantic, while exact original serialization stays hash-bound', async () => {
  const h = harness(); fill(h); successful(h, { change: value => { value.request = Object.fromEntries(Object.entries(value.request).reverse()); } });
  h.submit(); await flush(); assert.equal(h.element('wav-preparation-result').hidden, false);
});


test('bare .wav display basename is accepted consistently with native and backend', async () => {
  const h = harness(); fill(h); h.choose(wav({ name: '.wav' })); h.ack(); successful(h); h.submit(); await flush();
  assert.equal(h.posts().length, 1); assert.equal(envelope(h.posts()[0]).request.filename, '.wav');
  assert.equal(h.element('wav-preparation-result').hidden, false);
  const refreshed = harness({ stored: h.values.get(WAV_PREPARATION_STORAGE) });
  refreshed.click('open-wav-preparation'); refreshed.fetchWith(() => ok(success(refreshed))); refreshed.click('check-wav-preparation'); await flush();
  assert.equal(refreshed.element('wav-preparation-result').hidden, false);
});

test('lone UTF-16 surrogates in filename or declaration are rejected before bytes are read', async () => {
  for (const invalid of ['\ud800', '\udfff', '\ud800x', 'x\udfff']) {
    const value = JSON.parse(`"${invalid}"`);
    for (const field of ['filename', 'license']) {
      const h = harness(); let reads = 0; fill(h);
      h.choose(wav({ name: field === 'filename' ? `${value}.wav` : 'source.wav', arrayBuffer: async () => { reads++; return wav().arrayBuffer(); } }));
      if (field === 'license') h.input('wav-preparation-license', `My recording ${value}`);
      h.ack(); h.submit(); await flush();
      assert.equal(reads, 0, `${field}: ${invalid}`); assert.equal(h.posts().length, 0); assert.match(h.message(), /文件名或权利声明无效/);
    }
  }
});

test('valid emoji surrogate pairs preserve filename and declaration identities exactly', async () => {
  const filename = '🎵.wav', declaration = '本人拥有这段 🎵 录音。';
  const h = harness(); fill(h); h.choose(wav({ name: filename })); h.input('wav-preparation-license', declaration); h.ack(); successful(h); h.submit(); await flush();
  assert.equal(h.posts().length, 1); const parsed = envelope(h.posts()[0]);
  assert.equal(parsed.request.filename, filename); assert.equal(parsed.request.license, declaration);
  assert.equal(h.saved().requestJson, parsed.requestJson); assert.equal(h.element('wav-preparation-result').hidden, false);
});

// A fixed number of event-loop ticks is not completion of asynchronous hashing.
test('controlled digest delay keeps preparation pending beyond twelve ticks until actual completion', async () => {
  const hashing = deferred(); let calls = 0, firstArgs;
  const h = harness({ digest: (...args) => {
    if (++calls === 1) { firstArgs = args; return hashing.promise; }
    return webcrypto.subtle.digest(...args);
  } });
  fill(h); successful(h); h.submit(); await until(() => calls === 1);
  await flush();
  assert.equal(h.element('wav-preparation-result').hidden, true);
  assert.equal(h.posts().length, 0);
  assert.equal(h.controller.busy(), true);
  hashing.resolve(await webcrypto.subtle.digest(...firstArgs));
  await until(() => !h.element('wav-preparation-result').hidden);
  assert.equal(h.posts().length, 1);
  assert.equal(h.controller.busy(), false);
  assert.equal(envelope(h.posts()[0]).request.acknowledged, true);
});


for (const destination of ['stems', 'media']) test(`verified prepared bytes explicitly reach ${destination} only once with fetch lock released`, async () => {
  let deliveries = 0, received;
  const h = harness({ captureHandoff: selected => { assert.equal(selected, destination); return async (file, current) => {
    assert.equal(h.controller.busy(), false); assert.equal(current(), true); received = file; deliveries++;
  }; } });
  fill(h); successful(h); h.submit(); await until(() => !h.element('wav-preparation-result').hidden);
  const result = resultFor(h), bytes = new Uint8Array(768044), gate = deferred();
  h.fetchWith(() => gate.promise);
  const button = h.element('wav-preparation-result').children.find(n => n.id === `use-prepared-${destination}`);
  button.click(); button.click(); assert.equal(deliveries, 0);
  gate.resolve(new Response(bytes, {headers: {'content-length': String(bytes.length)}}));
  await until(() => deliveries === 1);
  assert.equal(received.name, 'prepared.wav'); assert.equal(sha(new Uint8Array(await received.arrayBuffer())), result.downloads.derived.sha256);
  assert.equal(h.element('wav-preparation-dialog').open, false); assert.equal(h.urls.length, 0);
  assert.equal(h.requests.filter(r => r.url.endsWith('/derived')).length, 1);
  assert.equal(h.requests.at(-1).options.headers['X-Bugu-Token'], 'test');
  assert.equal(h.values.size, 1); assert.ok(!h.values.get(WAV_PREPARATION_STORAGE).includes('audio/wav'));
});
for (const failure of ['corrupt', 'short', 'oversize', 'refused', 'close', 'popstate', 'pagehide', 'session', 'instance']) test(`prepared handoff rejects ${failure} bytes/ownership`, async () => {
  let deliveries = 0;
  const h = harness({captureHandoff: () => async () => { deliveries++; }});
  fill(h); successful(h); h.submit(); await until(() => !h.element('wav-preparation-result').hidden);
  const gate = deferred(); h.fetchWith(() => gate.promise);
  h.element('wav-preparation-result').children.find(n => n.id === 'use-prepared-stems').click();
  if (failure === 'close') h.click('close-wav-preparation');
  if (['popstate', 'pagehide'].includes(failure)) h.emitWindow(failure);
  if (failure === 'session') { h.ctx.sessionEpoch++; h.controller.update(); }
  if (failure === 'instance') { h.ctx.instanceId = 'other'; h.controller.update(); }
  const bytes = new Uint8Array(failure === 'short' ? 768043 : failure === 'oversize' ? 768045 : 768044);
  if (failure === 'corrupt') bytes[50] = 1;
  gate.resolve(new Response(bytes, {status: failure === 'refused' ? 403 : 200}));
  await flush(); assert.equal(deliveries, 0); assert.equal(h.urls.length, 0);
});
test('destination refusal occurs before derived download and preserves preparation result', async () => {
  const h = harness({captureHandoff: () => { throw new Error('Target already has a selected file.'); }});
  fill(h); successful(h); h.submit(); await until(() => !h.element('wav-preparation-result').hidden);
  const count = h.requests.length;
  h.element('wav-preparation-result').children.find(n => n.id === 'use-prepared-media').click(); await flush();
  assert.equal(h.requests.length, count); assert.match(h.message(), /already has/); assert.equal(h.element('wav-preparation-result').hidden, false);
});

test('late derived SHA completion after dismissal never invokes handoff',async()=>{
 let pause=false, calls=0, args;const gate=deferred();let deliveries=0;
 const h=harness({digest:(...input)=>{if(pause){calls++;args=input;return gate.promise;}return webcrypto.subtle.digest(...input);},captureHandoff:()=>async()=>{deliveries++;}});
 fill(h);successful(h);h.submit();await until(()=>!h.element('wav-preparation-result').hidden);
 pause=true;h.fetchWith(()=>new Response(new Uint8Array(768044)));
 h.element('wav-preparation-result').children.find(n=>n.id==='use-prepared-media').click();await until(()=>calls===1);
 h.click('close-wav-preparation');gate.resolve(await webcrypto.subtle.digest(...args));await flush();assert.equal(deliveries,0);assert.equal(h.controller.busy(),false);
});
test('explicit original-owner restoration exposes same verified derived handoff',async()=>{
 const initial=harness();fill(initial);successful(initial);initial.submit();await until(()=>!initial.element('wav-preparation-result').hidden);
 const value=resultFor(initial,{restored:true}), candidate={id:'old-preparation',filename:value.request.filename,blocked:false,originalSha256:value.request.original_sha256,preparedSha256:value.nativeManifest.prepared.sha256};let received;
 const h=harness({context:{catalog:{status:'available',fingerprint:'c'.repeat(64),preparations:[candidate]}},captureHandoff:()=>async file=>{received=file;}});
 h.fetchWith(url=>url==='/api/recovery/preparations/restore'?ok({operationId:'operation-1'}):ok({id:'operation-1',kind:'restore-preparation',status:'succeeded',receiptStatus:'persisted',wavPreparation:value}));
 h.click('open-wav-preparation');h.element('wav-preparation-recovery').children.find(n=>n.tag==='button').click();await until(()=>!h.element('wav-preparation-result').hidden);
 h.fetchWith(()=>new Response(new Uint8Array(768044)));h.element('wav-preparation-result').children.find(n=>n.id==='use-prepared-stems').click();await until(()=>received);
 assert.equal(received.name,'prepared.wav');assert.equal(received.size,768044);assert.equal(h.posts().length,1);assert.equal(h.posts()[0].url,'/api/recovery/preparations/restore');
});

test('handoff focuses destination only after close and queued close never steals it or invalidates reopened form',async()=>{
 let focused=false;const h=harness({captureHandoff:()=>async()=>()=>{assert.equal(h.element('wav-preparation-dialog').open,false);focused=true;}});
 fill(h);successful(h);h.submit();await until(()=>!h.element('wav-preparation-result').hidden);
 const dialog=h.element('wav-preparation-dialog');dialog.close=function(){this.open=false;};
 h.fetchWith(()=>new Response(new Uint8Array(768044)));h.element('wav-preparation-result').children.find(n=>n.id==='use-prepared-stems').click();await until(()=>focused);
 assert.notEqual(h.element('open-wav-preparation').focused,true);
 h.click('open-wav-preparation');h.input('wav-preparation-license','New edit');h.ack();dialog.emit('close');
 assert.equal(dialog.open,true);assert.equal(h.element('wav-preparation-ack').checked,true);assert.equal(h.element('wav-preparation-license').value,'New edit');assert.notEqual(h.element('open-wav-preparation').focused,true);
});

function chooseTarget(h, choice) { h.element('wav-preparation-target').value = choice; h.element('wav-preparation-target').emit('change'); }
for (const [bpm, frames] of [[120,384000],[125,368640],[128,360000],[144,320000],[150,307200]]) {
  test(`production preparation ${bpm} BPM freezes exact request, validates result and hands off target identity`, async () => {
    let identity, received;
    const h = harness({captureHandoff: (destination, target) => { identity = target; return async file => { received = file; }; }});
    fill(h, '0.029'); chooseTarget(h, String(bpm)); assert.equal(h.element('wav-preparation-ack').checked, false);
    assert.match(h.element('wav-preparation-window').textContent, new RegExp(`${frames} 帧`));
    h.ack(); successful(h); h.submit(); await until(() => !h.element('wav-preparation-result').hidden);
    const r = envelope(h.posts()[0]).request;
    assert.equal(r.schema, 'bugu.sme.wav-preparation-request/constant-tempo-v1'); assert.equal(r.profile,'mono48k-four-bar-constant-tempo/v1'); assert.equal(r.bpm,bpm); assert.equal(Object.keys(r).length,11);
    assert.match(contents(h.element('wav-preparation-result')), new RegExp(`${frames} 帧`));
    h.fetchWith(() => new Response(new Uint8Array(44 + frames * 2)));
    h.element('wav-preparation-result').children.find(n => n.id === 'use-prepared-stems').click(); await until(() => received);
    assert.deepEqual(JSON.parse(JSON.stringify(identity)),{profile:'mono48k-four-bar-constant-tempo/v1',bpm,frames}); assert.equal(received.size,44 + 2 * frames);
  });
}
test('legacy default request remains ten fields without BPM',async()=>{
 const h=harness();fill(h);h.submit();await until(()=>h.posts().length);const r=envelope(h.posts()[0]).request;
 assert.equal(r.schema,'bugu.sme.wav-preparation-request/v1');assert.equal(Object.keys(r).length,10);assert.equal(Object.hasOwn(r,'bpm'),false);
});
for (const change of ['target','close-reopen','session']) test(`new target ignores asynchronous old file read after ${change}`,async()=>{
 const gate=deferred(),h=harness();fill(h);chooseTarget(h,'128');h.choose(wav({arrayBuffer:()=>gate.promise}));h.ack();h.submit();
 if(change==='target')chooseTarget(h,'150');
 if(change==='close-reopen'){h.click('close-wav-preparation');h.click('open-wav-preparation');}
 if(change==='session'){h.ctx.sessionEpoch++;h.controller.update();}
 gate.resolve(new Uint8Array(44).buffer);await flush();assert.equal(h.posts().length,0);assert.equal(h.element('wav-preparation-result').hidden,true);assert.equal(h.element('wav-preparation-ack').checked,false);
});
test('tempo retry restores exact target and rejects a new BPM under original request ID',async()=>{
 const first=harness();fill(first);chooseTarget(first,'128');first.ack();first.submit();await until(()=>first.posts().length);await flush();
 const h=harness({stored:first.values.get(WAV_PREPARATION_STORAGE)});h.click('open-wav-preparation');assert.equal(h.element('wav-preparation-target').value,'128');assert.equal(h.element('wav-preparation-target').disabled,true);
 h.choose();chooseTarget(h,'150');h.ack();h.submit();await flush();assert.equal(h.posts().length,0);assert.match(h.message(),/不符/);
 chooseTarget(h,'128');h.ack();h.submit();await until(()=>h.posts().length);assert.deepEqual(Buffer.from(h.posts()[0].options.body),Buffer.from(first.posts()[0].options.body));assert.deepEqual({...h.posts()[0].options.headers},{...first.posts()[0].options.headers});
});
for(const corruption of ['schema','frames','bytes','bpm'])test(`new target rejects mismatched result ${corruption}`,async()=>{
 const h=harness();fill(h);chooseTarget(h,'150');h.ack();successful(h,{change:v=>{
 if(corruption==='schema')v.nativeManifest.schema='bugu.sme.wav-preparation-manifest/v1';
 if(corruption==='frames')v.nativeManifest.prepared.frames=384000;
 if(corruption==='bytes')v.nativeManifest.prepared.bytes=768044;
 if(corruption==='bpm')v.request={...v.request,bpm:128};
 }});h.submit();await until(()=>h.message().includes('不能确认'));assert.equal(h.element('wav-preparation-result').hidden,true);
});
test('restored tempo manifest rebinds fields and handoff to original profile, not current selection',async()=>{
 const first=harness();fill(first);chooseTarget(first,'150');first.ack();first.submit();await until(()=>first.posts().length);
 const value=resultFor(first,{restored:true}),candidate={id:'old-tempo',filename:value.request.filename,blocked:false,originalSha256:value.request.original_sha256,preparedSha256:value.nativeManifest.prepared.sha256};let target;
 const h=harness({context:{catalog:{status:'available',fingerprint:'c'.repeat(64),preparations:[candidate]}},captureHandoff:(_,t)=>{target=t;return async()=>{};}});
 h.click('open-wav-preparation');chooseTarget(h,'128');
 h.fetchWith(url=>url==='/api/recovery/preparations/restore'?ok({operationId:'operation-1'}):ok({id:'operation-1',kind:'restore-preparation',status:'succeeded',receiptStatus:'persisted',wavPreparation:value}));
 h.element('wav-preparation-recovery').children.find(n=>n.tag==='button').click();await until(()=>!h.element('wav-preparation-result').hidden);
 assert.equal(h.element('wav-preparation-target').value,'150');assert.equal(h.element('wav-preparation-ack').checked,false);
 h.fetchWith(()=>new Response(new Uint8Array(614444)));h.element('wav-preparation-result').children.find(n=>n.id==='use-prepared-stems').click();await until(()=>target);assert.equal(target.bpm,150);assert.equal(target.frames,307200);assert.equal(h.posts().length,1);
});

test('browser preparation frame facts match shared constant-tempo contract',()=>{for(const bpm of [120,125,128,144,150])assert.equal(preparationTarget(String(bpm)).frames,constantTempoFacts(bpm).loop_frames);});

for(const change of ['target','close-reopen','session'])test(`tempo verified handoff rejects stale download after ${change}`,async()=>{
 let delivered=0;const h=harness({captureHandoff:()=>async()=>{delivered++;}});fill(h);chooseTarget(h,'128');h.ack();successful(h);h.submit();await until(()=>!h.element('wav-preparation-result').hidden);
 assert.equal(h.element('wav-preparation-result').children.some(n=>n.id==='use-prepared-media'),false);
 const gate=deferred();h.fetchWith(()=>gate.promise);h.element('wav-preparation-result').children.find(n=>n.id==='use-prepared-stems').click();
 if(change==='target')chooseTarget(h,'150');
 if(change==='close-reopen'){h.click('close-wav-preparation');h.click('open-wav-preparation');}
 if(change==='session'){h.ctx.sessionEpoch++;h.controller.update();}
 gate.resolve(new Response(new Uint8Array(720044)));await flush();assert.equal(delivered,0);assert.equal(h.element('wav-preparation-result').hidden,true);assert.equal(h.element('wav-preparation-ack').checked,false);
});
test('tempo original query restores frozen BPM after completed result was invalidated',async()=>{
 const h=harness();fill(h);chooseTarget(h,'144');h.ack();successful(h);h.submit();await until(()=>!h.element('wav-preparation-result').hidden);
 chooseTarget(h,'legacy');assert.equal(h.element('wav-preparation-result').hidden,true);h.click('check-wav-preparation');await until(()=>!h.element('wav-preparation-result').hidden);
 assert.equal(h.element('wav-preparation-target').value,'144');assert.equal(h.posts().length,1);assert.match(contents(h.element('wav-preparation-result')),/320000 帧/);
});


for(const waitForPersistence of [false,true])test(`controlled-boundary WAV second digest ${waitForPersistence?'persisted handoff retains exact old pointer':'premature handoff misses later pointer'}`,async()=>{
 const gate=controlledDigestGate(2),events=gate.events;let original,h,primaryError;
 try {
  original=harness({digest:gate.digest,witnessEvents:events});fill(original);original.submit();
  await waitForUi(gate.entered,'controlled second preparation digest entered');await flush();
  assert.equal(original.values.get(WAV_PREPARATION_STORAGE),undefined);assert.equal(original.posts().length,0);
  events.push({event:'old-twelve-turn-boundary',hasPointer:original.values.has(WAV_PREPARATION_STORAGE),posts:original.posts().length});
  const candidate={id:'candidate-1',filename:'old.wav',blocked:false,originalSha256:'a'.repeat(64),preparedSha256:'b'.repeat(64)};
  const nextContext={instanceId:'instance-2',catalog:{status:'available',fingerprint:'c'.repeat(64),preparations:[candidate]}};
  let oldPointer;
  if(!waitForPersistence)h=harness({stored:original.values.get(WAV_PREPARATION_STORAGE),context:nextContext,witnessEvents:events});
  gate.release();
  await waitForUi(()=>original.values.has(WAV_PREPARATION_STORAGE)&&original.posts().length===1&&/结果未确认/.test(original.message()),'initial pointer persisted and POST returned unknown');
  oldPointer=original.values.get(WAV_PREPARATION_STORAGE);assert.equal(JSON.parse(oldPointer).status,'unknown');
  assert.equal(JSON.parse(oldPointer).envelopeSha256,sha(original.posts()[0].options.body));assert.equal(gate.events.find(e=>e.event==='real-digest-computed'&&e.call===2).sha256,JSON.parse(oldPointer).envelopeSha256);
  events.push({event:'frozen-initial-pointer',value:oldPointer});
  if(waitForPersistence)h=harness({stored:oldPointer,context:nextContext,witnessEvents:events});
  else assert.equal(h.values.get(WAV_PREPARATION_STORAGE),undefined);
  assert.equal(h.controller.busy(),false);h.click('open-wav-preparation');
  const button=h.element('wav-preparation-recovery').children.find(e=>e.tag==='button');assert.equal(button.disabled,false);button.click();
  await waitForUi(()=>h.posts().length===1&&/结果未确认/.test(h.message()),'fresh restore POST returned unknown');
  assert.equal(h.posts().length,1);assert.equal(h.saved().kind,'restore-preparation');assert.equal(h.saved().instanceId,'instance-2');
  assert.equal(h.values.get(`${WAV_PREPARATION_STORAGE}.retained.instance-1.request-1`),waitForPersistence?oldPointer:undefined);
  assert.equal(original.values.get(WAV_PREPARATION_STORAGE),oldPointer);
 }catch(error){primaryError=error;throw error;}finally{
  gate.release();const cleanupErrors=[];
  try{
   for(const [label,instance,required] of [['original',original,Boolean(original)],['fresh',h,Boolean(h?.posts().length)]]){
    if(!required)continue;
    try{await waitForUi(()=>instance.posts().length===1&&/结果未确认/.test(instance.message()),`controlled ${label} cleanup completion`);}
    catch(error){cleanupErrors.push({label,message:error.message,error});}
   }
   if(!primaryError&&cleanupErrors.length)throw cleanupErrors[0].error;
  }finally{console.log(JSON.stringify({witness:'controlled-wav',waitForPersistence,primaryError:primaryError?.message,cleanupErrors:cleanupErrors.map(({label,message})=>({label,message})),events}));}
 }
});
