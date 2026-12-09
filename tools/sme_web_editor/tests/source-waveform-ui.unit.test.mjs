// Pure production-module/DOM-state evidence. No browser layout, audio, or native executable is exercised.
import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import { mountSourceWaveform, validateSourceWaveform, sourceWaveformLayers, sourceWaveformGeometry,
  sourceWaveformFrameAtX, sourceWaveformFrameX, snapSourceFrame, sourceExitCue, proposeSourceExitCue, SOURCE_WAVEFORM } from '../web/source_waveform.ts';

const hash = char => char.repeat(64);
function session(schema = 'bugu.sme.web-draft/v1') {
  const groups = ['开场', '尾声'].map((id, index) => ({ id, name: id, segment_id: `segment-${index}`,
    layers: Array.from({ length: 2 }, (_, number) => ({ id: `layer-${index}-${number}`, name: `Track ${number}`,
      sound_id: `sound-${index}-${number}`, sound_name: `Sound ${number}`, path: `media/source-${index}-${number}.wav`, gain_db: -12 })) }));
  return { id: 'session / Ω', revision: 2, locked: false, draft: { schema, document_revision: 3, draft_sha256: hash('a'),
    ...(schema.endsWith('/v3') ? { states: groups } : { scenes: groups }) } };
}
function binding(s = session(), index = 0) {
  const layer = sourceWaveformLayers(s)[index];
  return { sessionId: s.id, revision: s.revision, draftSha256: s.draft.draft_sha256, layerId: layer.layerId, soundId: layer.soundId, relativePath: layer.relativePath };
}
function waveform(s = session(), index = 0, changes = {}) {
  const base = { schema: 'bugu.sme.source-waveform/v1', ...binding(s, index), fileSha256: hash('b'), fileBytes: 244,
    sampleRate: 8000, channels: 1, frames: 100, sampleFormat: 'pcm_s16le', bucketFrames: 1,
    peaks: Array.from({ length: 100 }, (_, i) => ({ min: i % 2 ? -0.5 : 0, max: i % 2 ? 0.75 : 0 })) };
  return { ...base, ...changes };
}
class Element {
  constructor(tag, document) {
    this.tag = tag; this.ownerDocument = document; this.children = []; this.parentNode = null; this.events = new Map(); this.attributes = new Map();
    this.dataset = {}; this.hidden = false; this.disabled = false; this.value = ''; this.textContent = ''; this.className = ''; this.rect = { left: 0, width: 1000 };
    this.captured = new Set(); this.classList = { add: name => { this.className += ` ${name}`; } };
  }
  append(...children) { for (const child of children) { child.parentNode = this; this.children.push(child); } }
  replaceChildren(...children) { for (const child of this.children) child.parentNode = null; this.children = []; this.append(...children); }
  remove() { if (this.parentNode) this.parentNode.children = this.parentNode.children.filter(child => child !== this); this.parentNode = null; }
  addEventListener(name, handler) { if (!this.events.has(name)) this.events.set(name, []); this.events.get(name).push(handler); }
  setAttribute(key, value) { this.attributes.set(key, String(value)); }
  getAttribute(key) { return this.attributes.get(key) ?? null; }
  setCustomValidity(message) { this.validationMessage = message; }
  reportValidity() { return !this.validationMessage; }
  getBoundingClientRect() { return this.rect; }
  focus() { this.ownerDocument.activeElement = this; }
  setPointerCapture(id) { this.captured.add(id); }
  hasPointerCapture(id) { return this.captured.has(id); }
  releasePointerCapture(id) { this.captured.delete(id); emit(this, 'lostpointercapture', { pointerId: id }); }
}
function emit(node, name, values = {}) {
  const event = { prevented: false, preventDefault() { this.prevented = true; }, ...values };
  for (const handler of node.events.get(name) || []) handler(event);
  return event;
}
const flatten = node => [node, ...node.children.flatMap(flatten)];
const text = node => flatten(node).map(item => item.textContent).join(' ');
const settle = () => new Promise(resolve => setImmediate(resolve));
const deferred = () => { let resolve, reject; const promise = new Promise((yes, no) => { resolve = yes; reject = no; }); return { promise, resolve, reject }; };
function harness({ initial = session(), disabled = false, token = 'test-token', fetch: injected, exitCueEditable = false, applyExitCue } = {}) {
  const document = { createElement: tag => new Element(tag, document), createElementNS: (_namespace, tag) => new Element(tag, document) };
  const container = new Element('main', document), requests = [];
  const model = { session: initial, disabled, token, exitCueEditable, applyExitCue, fetch: async (url, options) => {
    requests.push({ url, options });
    return injected ? injected(url, options, requests.length) : Response.json(waveform(initial));
  } };
  const handle = mountSourceWaveform(container, model), root = container.children[0];
  const action = name => flatten(root).find(node => node.dataset.waveformAction === name);
  const control = name => flatten(root).find(node => node.dataset.waveformControl === name);
  const byClass = name => flatten(root).find(node => node.className.split(' ').includes(name));
  return { model, handle, root, container, requests, action, control, byClass,
    update(changes) { Object.assign(model, changes); handle.update({ ...model }); },
    async load() { emit(action('load'), 'click'); await settle(); },
    change(name, value) { const node = control(name); node.value = String(value); emit(node, 'change'); },
    choose(index) { const select = control('layer'); select.value = select.children[index].value; emit(select, 'change'); },
  };
}

test('valid source responses are copied and float overrange is preserved, not clipped', () => {
  for (const [format, bytes] of [['pcm_u8', 1], ['pcm_s16le', 2], ['pcm_s24le', 3], ['pcm_s32le', 4], ['float32le', 4]]) {
    const source = waveform(undefined, 0, { sampleFormat: format, fileBytes: 44 + 100 * bytes });
    if (format === 'float32le') source.peaks[1] = { min: -2.25, max: 3.5 };
    const result = validateSourceWaveform(source, binding());
    assert.deepEqual(result, source); assert.notEqual(result, source); assert.notEqual(result.peaks, source.peaks); assert.notEqual(result.peaks[0], source.peaks[0]);
    source.peaks[0].min = -0.75; assert.equal(result.peaks[0].min, 0);
    if (format === 'float32le') { assert.equal(result.peaks[1].min, -2.25); assert.equal(sourceWaveformGeometry(result).amplitude, 3.5); }
  }
});
test('validation fails closed for identity/hash, range, format, and exact bin length corruption', () => {
  const corruptions = [
    value => { value.schema = 'bugu.sme.source-waveform/v2'; }, value => { value.sessionId = 'other'; }, value => { value.revision++; },
    value => { value.draftSha256 = hash('c'); }, value => { value.layerId = 'other'; }, value => { value.soundId = 'other'; },
    value => { value.relativePath = 'other.wav'; }, value => { value.relativePath = '../source.wav'; }, value => { value.fileSha256 = 'not-a-hash'; },
    value => { value.fileSha256 = hash('B'); }, value => { delete value.fileSha256; }, value => { value.extra = true; },
    value => { value.fileBytes = 43; }, value => { value.fileBytes = SOURCE_WAVEFORM.maxFileBytes + 1; }, value => { value.fileBytes = 243; },
    value => { value.sampleRate = 7999; }, value => { value.sampleRate = 192001; }, value => { value.sampleRate = 8000.5; },
    value => { value.channels = 0; }, value => { value.channels = 3; }, value => { value.frames = 0; }, value => { value.frames = 1.5; },
    value => { value.frames = Number.MAX_SAFE_INTEGER; }, value => { value.sampleFormat = 'pcm_fabricated'; }, value => { value.sampleFormat = '__proto__'; },
    value => { value.bucketFrames = 0; }, value => { value.bucketFrames = 2; }, value => { value.peaks.pop(); }, value => { value.peaks.push({ min: 0, max: 0 }); },
    value => { value.peaks = Array.from({ length: 1025 }, () => ({ min: 0, max: 0 })); }, value => { value.peaks = null; },
    value => { value.peaks[0] = { min: -1, max: 1 }; }, value => { value.peaks[0] = { min: -1.01, max: 0 }; },
    value => { value.peaks[0] = { min: 0.1, max: 0 }; }, value => { value.peaks[0] = { min: NaN, max: 0 }; },
    value => { value.peaks[0] = { min: 0, max: Infinity }; }, value => { value.peaks[0] = { min: 0 }; },
    value => { value.peaks[0] = { min: 0, max: 0, extra: true }; }, value => { value.peaks[0] = null; },
    value => { value.sampleFormat = 'float32le'; value.fileBytes = 444; value.peaks[0] = { min: 0, max: 3.5e38 }; },
  ];
  for (const mutate of corruptions) { const value = waveform(); mutate(value); assert.throws(() => validateSourceWaveform(value, binding()), /无效或已过期/, mutate.toString()); }
});
test('relative paths reject absolute, backslash, traversal, empty segments, and control characters', () => {
  for (const path of ['/tmp/source.wav', 'C:/source.wav', 'media\\source.wav', 'media/./source.wav', 'media/../source.wav', 'media//source.wav', 'media/\u0000source.wav']) {
    const s = session(); s.draft.scenes[0].layers[0].path = path;
    assert.equal(sourceWaveformLayers(s).length, 3, path);
    const value = waveform(); value.relativePath = path;
    assert.throws(() => validateSourceWaveform(value, { ...binding(), relativePath: path }));
  }
});
test('all V1/V2 scenes and V3 states contribute selectable tracks; ambiguous IDs are excluded', () => {
  for (const schema of ['bugu.sme.web-draft/v1', 'bugu.sme.web-draft/v2', 'bugu.sme.web-draft/v3']) {
    const s = session(schema), h = harness({ initial: s });
    const options = h.control('layer').children; assert.equal(options.length, 4); assert.match(options[0].textContent, /开场/); assert.match(options[3].textContent, /尾声/);
    assert.equal(h.requests.length, 0); assert.equal(h.byClass('source-waveform-content').hidden, true);
    assert.match(text(h.root), /未应用 gain、Cue/); assert.match(text(h.root), /不编辑 Cue/); assert.match(text(h.root), /不播放声音/);
    const groups = schema.endsWith('/v3') ? s.draft.states : s.draft.scenes;
    groups[1].layers[1].id = groups[0].layers[0].id; assert.equal(sourceWaveformLayers(s).length, 2);
    h.handle.destroy();
  }
});
test('explicit load sends one same-origin authenticated bounded read, with no optimistic document changes', async () => {
  const s = session(), before = JSON.stringify(s), h = harness({ initial: s });
  emit(h.action('load'), 'click'); emit(h.action('load'), 'click'); await settle();
  assert.equal(h.requests.length, 1); assert.equal(JSON.stringify(s), before);
  const { url, options } = h.requests[0];
  assert.equal(url, `/api/sessions/${encodeURIComponent(s.id)}/waveform`); assert.equal(options.method, 'POST');
  assert.deepEqual(JSON.parse(options.body), { layerId: 'layer-0-0', expectedRevision: 2, expectedSourceSha256: hash('a') });
  assert.deepEqual(options.headers, { 'X-Bugu-Token': 'test-token', 'Content-Type': 'application/json' });
  for (const key of ['mode', 'credentials']) assert.equal(options[key], 'same-origin');
  assert.equal(options.cache, 'no-store'); assert.equal(options.redirect, 'error'); assert.equal(options.signal.aborted, false);
  assert.equal(h.byClass('source-waveform-content').hidden, false); assert.equal(h.control('start').value, '0'); assert.equal(h.control('end').value, '100');
  assert.match(text(h.byClass('source-waveform-metadata')), /8000 Hz/); assert.match(text(h.byClass('source-waveform-metadata')), /100 样本/);
  assert.match(text(h.byClass('source-waveform-metadata')), /0.0125 秒/); assert.match(text(h.byClass('source-waveform-metadata')), /真实最小\/最大值/);
  assert.equal(h.byClass('source-waveform-peaks').getAttribute('d').match(/M /g).length, 100);
  assert.equal(h.byClass('source-waveform-plot').getAttribute('tabindex'), '0'); assert.equal(h.byClass('source-waveform-status').getAttribute('aria-live'), 'polite');
});
test('geometry represents exact original timing, nonuniform final bucket, silence and the 1024 bucket cap', () => {
  for (const frames of [1, 2, 3, 100, 1024, 1025, 2051, 20971000]) {
    const bucketFrames = Math.ceil(frames / 1024), count = Math.ceil(frames / bucketFrames);
    const value = waveform(undefined, 0, { frames, bucketFrames, peaks: Array.from({ length: count }, () => ({ min: 0, max: 0 })) });
    const result = sourceWaveformGeometry(value); assert.equal(result.amplitude, 1); assert.equal(result.path.match(/M /g).length, count); assert.ok(count <= 1024);
    assert.doesNotMatch(result.path, /NaN|Infinity/); assert.match(result.path, new RegExp(`H ${SOURCE_WAVEFORM.right.toFixed(3)} V `));
    assert.equal(result.ticks[0].frame, 0); assert.equal(result.ticks.at(-1).frame, frames); assert.equal(Number(result.ticks.at(-1).seconds), frames / 8000);
    for (const tick of result.ticks) { assert.ok(Number.isInteger(tick.frame)); assert.equal(tick.x, sourceWaveformFrameX(tick.frame, frames)); }
  }
  const value = waveform(undefined, 0, { sampleFormat: 'float32le', fileBytes: 444 }); value.peaks[0] = { min: -3.4028234663852886e38, max: 2.25 };
  assert.doesNotMatch(sourceWaveformGeometry(value).path, /NaN|Infinity/);
});
test('float overrange remains visible as real amplitude, while unsupported or malformed sources show no waveform', async () => {
  const value = waveform(undefined, 0, { sampleFormat: 'float32le', fileBytes: 444 }); value.peaks[0] = { min: -2.5, max: 3.25 };
  const h = harness({ fetch: async () => Response.json(value) }); await h.load();
  assert.match(h.byClass('source-waveform-amplitude').textContent, /±3.25/); assert.match(h.byClass('source-waveform-amplitude').textContent, /未削波/);
  for (const response of [Response.json({ error: { code: 'unsupported_format', message: 'Only PCM or float32 is supported.' } }, { status: 422 }),
    Response.json({ ...waveform(), soundId: 'stale' }), new Response('<html>not JSON</html>', { headers: { 'content-type': 'text/html' } }),
    new Response('{bad json}', { headers: { 'content-type': 'application/json' } })]) {
    const broken = harness({ fetch: async () => response }); await broken.load(); assert.equal(broken.byClass('source-waveform-content').hidden, true);
    assert.equal(broken.byClass('source-waveform-peaks').getAttribute('d'), ''); assert.match(broken.byClass('source-waveform-status').textContent, /未显示源波形/);
  }
});
test('response header and streamed-body limits cancel oversized JSON without rendering peaks', async () => {
  for (const header of [true, false]) {
    let cancelled = false;
    const body = new ReadableStream({ start(controller) { controller.enqueue(new Uint8Array(header ? 1 : SOURCE_WAVEFORM.maxResponseBytes + 1)); }, cancel() { cancelled = true; } });
    const response = new Response(body, { headers: { 'content-type': 'application/json', ...(header ? { 'content-length': String(SOURCE_WAVEFORM.maxResponseBytes + 1) } : {}) } });
    const h = harness({ fetch: async () => response }); await h.load();
    assert.equal(cancelled, true); assert.equal(h.byClass('source-waveform-content').hidden, true); assert.match(h.byClass('source-waveform-status').textContent, /超过读取上限/);
  }
});
test('session, revision, source, layer source, schema, token, lock and disabled updates abort and clear stale payloads', async () => {
  const changes = [
    h => { h.model.session = { ...h.model.session, id: 'replacement' }; },
    h => { h.model.session.revision++; }, h => { h.model.session.draft.draft_sha256 = hash('c'); },
    h => { h.model.session.draft.document_revision++; }, h => { h.model.session.draft.scenes[0].layers[0].sound_id = 'replacement'; },
    h => { h.model.session.draft.scenes[0].layers[0].path = 'media/new.wav'; },
    h => { h.model.session = session('bugu.sme.web-draft/v3'); }, h => { h.model.token = 'new-token'; },
    h => { h.model.disabled = true; }, h => { h.model.session.locked = true; }, h => { h.model.session = null; },
  ];
  for (const change of changes) {
    const pending = deferred(), original = session(), oldPayload = waveform(original), h = harness({ initial: original, fetch: () => pending.promise });
    emit(h.action('load'), 'click'); const signal = h.requests[0].options.signal; change(h); h.update({}); assert.equal(signal.aborted, true, change.toString());
    pending.resolve(Response.json(oldPayload)); await settle(); assert.equal(h.byClass('source-waveform-content').hidden, true, change.toString());
    assert.equal(h.requests.length, 1); assert.equal(h.byClass('source-waveform-peaks').getAttribute('d'), '');
  }
  const loaded = harness(); await loaded.load(); loaded.model.session.revision++; loaded.update({});
  assert.equal(loaded.byClass('source-waveform-content').hidden, true); assert.equal(text(loaded.byClass('source-waveform-metadata')), ''); assert.equal(loaded.requests.length, 1);
});
test('an old response or finally cannot replace a new track request or clear its busy state', async () => {
  const first = deferred(), second = deferred(), h = harness({ fetch: (_url, _options, count) => count === 1 ? first.promise : second.promise });
  emit(h.action('load'), 'click'); h.choose(3); assert.equal(h.requests[0].options.signal.aborted, true);
  emit(h.action('load'), 'click'); assert.equal(h.requests.length, 2);
  first.resolve(Response.json(waveform())); await settle(); assert.equal(h.byClass('source-waveform-content').hidden, true); assert.equal(h.action('load').disabled, true);
  assert.equal(h.root.getAttribute('aria-busy'), 'true'); second.resolve(Response.json(waveform(h.model.session, 3))); await settle();
  assert.equal(h.byClass('source-waveform-content').hidden, false); assert.match(text(h.byClass('source-waveform-metadata')), /source-1-1.wav/);
  assert.equal(h.action('load').disabled, false); assert.equal(h.root.getAttribute('aria-busy'), 'false');
});
test('unchanged authoritative updates retain loaded source without refetching', async () => {
  const h = harness(); await h.load(); const path = h.byClass('source-waveform-peaks').getAttribute('d');
  h.update({ session: structuredClone(h.model.session) });
  assert.equal(h.byClass('source-waveform-content').hidden, false); assert.equal(h.byClass('source-waveform-peaks').getAttribute('d'), path); assert.equal(h.requests.length, 1);
});
test('network failures and stale identities remain retryable without retaining old source data', async () => {
  const h = harness({ fetch: async (_url, _options, count) => {
    if (count === 1) throw new Error('network disconnected');
    if (count === 2) return Response.json({ ...waveform(), revision: 1 });
    return Response.json(waveform());
  } });
  for (let attempt = 1; attempt <= 2; attempt++) {
    await h.load(); assert.equal(h.byClass('source-waveform-content').hidden, true); assert.equal(h.action('load').disabled, false);
    assert.equal(h.byClass('source-waveform-peaks').getAttribute('d'), ''); assert.match(h.byClass('source-waveform-status').textContent, /未显示源波形/);
  }
  await h.load(); assert.equal(h.requests.length, 3); assert.equal(h.byClass('source-waveform-content').hidden, false);
});
test('bounded stereo responses with partial final bucket validate, and disabled-to-ready needs an explicit new load', async () => {
  const frames = 2051, bucketFrames = 3, peaks = Array.from({ length: 684 }, () => ({ min: -1, max: 0.75 }));
  const value = waveform(undefined, 0, { frames, bucketFrames, peaks, channels: 2, fileBytes: 44 + frames * 4, sampleRate: 44100 });
  assert.equal(validateSourceWaveform(value, binding()).peaks.length, 684);
  const h = harness({ fetch: async () => Response.json(value) }); await h.load();
  assert.equal(h.control('end').value, '2051'); assert.match(text(h.byClass('source-waveform-metadata')), /44100 Hz · 2 声道/);
  h.update({ disabled: true }); h.update({ disabled: false }); assert.equal(h.byClass('source-waveform-content').hidden, true); assert.equal(h.requests.length, 1);
  await h.load(); assert.equal(h.requests.length, 2); assert.equal(h.byClass('source-waveform-content').hidden, false);
});
test('cancel, close, destroy and retained handlers safely discard pending or displayed data', async () => {
  for (const action of ['cancel', 'close', 'destroy']) {
    const pending = deferred(), h = harness({ fetch: () => pending.promise }); emit(h.action('load'), 'click');
    if (action === 'destroy') h.handle.destroy(); else emit(h.action(action), 'click');
    assert.equal(h.requests[0].options.signal.aborted, true); pending.resolve(Response.json(waveform())); await settle();
    assert.equal(h.byClass('source-waveform-content').hidden, true); assert.equal(h.byClass('source-waveform-peaks').getAttribute('d'), '');
    if (action === 'destroy') { emit(h.action('load'), 'click'); h.handle.update(h.model); assert.equal(h.container.children.length, 0); assert.equal(h.requests.length, 1); }
  }
  const h = harness(); await h.load(); emit(h.action('close'), 'click'); h.change('start', 10); emit(h.action('all'), 'click');
  assert.equal(h.byClass('source-waveform-content').hidden, true); assert.equal(h.byClass('source-waveform-range').textContent, ''); assert.equal(h.requests.length, 1);
  await h.load(); assert.equal(h.requests.length, 2); assert.equal(h.byClass('source-waveform-content').hidden, false);
});
test('disabled, locked, missing-token, no-session and no-track states never request data', async () => {
  for (const options of [{ disabled: true }, { token: '' }, { initial: null }, { initial: { ...session(), locked: true } },
    { initial: { ...session(), draft: { ...session().draft, scenes: [] } } }]) {
    const h = harness(options); await h.load(); assert.equal(h.requests.length, 0); assert.equal(h.action('load').disabled, true);
  }
});
test('frame-to-pointer round trips snap to integer source samples across responsive widths', () => {
  for (const frames of [1, 100, 1025, 20971000]) for (const width of [320, 720, 1000, 1440]) for (const sample of [0, 1, Math.floor(frames / 2), frames]) {
    const clientX = 27 + sourceWaveformFrameX(sample, frames) / SOURCE_WAVEFORM.width * width;
    assert.equal(sourceWaveformFrameAtX(clientX, 27, width, frames), sample);
  }
  assert.equal(sourceWaveformFrameAtX(-10, 0, 1000, 100), 0); assert.equal(sourceWaveformFrameAtX(1100, 0, 1000, 100), 100);
  assert.equal(snapSourceFrame(1.49, 100), 1); assert.equal(snapSourceFrame(1.5, 100), 2); assert.throws(() => snapSourceFrame(NaN, 100));
  assert.throws(() => sourceWaveformFrameAtX(3, 0, 0, 100));
});
test('SVG rect remains its exact content viewport: decoration is external and responsive aspect ratios cannot letterbox', async () => {
  const css = await readFile(new URL('../web/source_waveform.css', import.meta.url), 'utf8');
  const declaration = selector => {
    const body = css.match(new RegExp(`${selector.replaceAll('.', '\\.') }\\{([^}]+)\\}`))?.[1];
    assert.ok(body, selector);
    return Object.fromEntries(body.split(';').filter(Boolean).map(part => part.split(':').map(value => value.trim())));
  };
  const plotCSS = declaration('.source-waveform-plot'), viewportCSS = declaration('.source-waveform-viewport');
  for (const property of ['border', 'padding', 'margin']) assert.equal(plotCSS[property], '0', `${property} must not displace the viewBox viewport`);
  assert.match(viewportCSS.border, /^1px solid /); assert.equal(viewportCSS['overflow-x'], 'auto');
  const frames = 384000, value = waveform(undefined, 0, { frames, sampleRate: 48000, channels: 2,
    fileBytes: 44 + frames * 4, bucketFrames: 375, peaks: Array.from({ length: 1024 }, () => ({ min: -0.5, max: 0.5 })) });
  const h = harness({ fetch: async () => Response.json(value) }); await h.load();
  const plot = h.byClass('source-waveform-plot'), viewport = h.byClass('source-waveform-viewport');
  assert.equal(plot.parentNode, viewport); assert.equal(plot.getAttribute('preserveAspectRatio'), 'none');
  assert.equal(plot.getAttribute('viewBox'), '0 0 1000 242');
  const border = 1, padding = Number.parseFloat(viewportCSS.padding), outerLeft = 31;
  for (const width of [720, 1000, 1440]) for (const height of [220, 260]) for (const scroll of [0, 43, 201.5]) {
    // The SVG's actual rect excludes the outer decoration and already tracks scroll.
    // Its aspect ratio deliberately differs from 1000 / 242; `none` keeps x scaling independent of height.
    plot.rect = { left: outerLeft + border + padding - scroll, width, height };
    for (const sample of [0, 1, 12345, 191999, 383999, frames]) {
      const clientX = plot.rect.left + sourceWaveformFrameX(sample, frames) / SOURCE_WAVEFORM.width * width;
      emit(plot, 'pointerdown', { button: 0, pointerId: 1, clientX });
      emit(plot, 'pointerup', { button: 0, pointerId: 1, clientX });
      assert.equal(h.control('start').value, String(sample), `${width}x${height}, scroll ${scroll}, sample ${sample}`);
      assert.equal(h.control('end').value, String(sample));
    }
  }
  assert.equal(h.requests.length, 1);
});
test('numeric ranges preserve exact integer and end-exclusive semantics without project/history writes', async () => {
  const h = harness(), before = JSON.stringify(h.model.session); await h.load(); h.change('start', 10); h.change('end', 80);
  assert.match(h.byClass('source-waveform-range').textContent, /\[10, 80\).*70 样本/); assert.match(h.byClass('source-waveform-range').textContent, /0.00875 秒/);
  for (const [name, value] of [['start', -1], ['start', 81], ['start', 10.5], ['end', 101], ['end', 9], ['end', '1e1'], ['start', ''], ['start', 'NaN']]) {
    h.change(name, value); assert.ok(h.control(name).validationMessage); assert.match(h.byClass('source-waveform-range').textContent, /\[10, 80\)/);
    emit(h.control(name), 'keydown', { key: 'Escape' });
  }
  h.change('end', 10); assert.match(h.byClass('source-waveform-range').textContent, /\[10, 10\).*0 样本/);
  assert.doesNotMatch(h.byClass('source-waveform-status').textContent, /范围未改变/);
  h.change('start', 0); h.change('end', 100); assert.match(h.byClass('source-waveform-range').textContent, /\[0, 100\)/);
  assert.equal(JSON.stringify(h.model.session), before); assert.equal(h.requests.length, 1);
});
test('keyboard boundaries move one source sample, enforce order and restore complete source selection', async () => {
  const h = harness(); await h.load(); const plot = h.byClass('source-waveform-plot');
  emit(plot, 'keydown', { key: 'ArrowLeft' }); assert.equal(h.control('end').value, '99');
  emit(plot, 'keydown', { key: 'ArrowRight', shiftKey: true }); assert.equal(h.control('start').value, '1');
  emit(plot, 'keydown', { key: 'Home' }); assert.equal(h.control('end').value, '1');
  emit(plot, 'keydown', { key: 'ArrowRight', shiftKey: true }); assert.equal(h.control('start').value, '1');
  emit(h.control('start'), 'keydown', { key: 'Home' }); assert.equal(h.control('start').value, '0');
  emit(h.control('end'), 'keydown', { key: 'ArrowUp' }); assert.equal(h.control('end').value, '2');
  emit(h.control('end'), 'keydown', { key: 'End' }); assert.equal(h.control('end').value, '100');
  emit(plot, 'keydown', { key: 'End', shiftKey: true }); assert.equal(h.control('start').value, '100');
  emit(h.action('all'), 'click'); assert.equal(h.control('start').value, '0'); assert.equal(h.control('end').value, '100'); assert.equal(h.requests.length, 1);
});
test('pointer selection uses the same sample transform, reverse drag, capture release, and interruption rollback', async () => {
  const h = harness(); await h.load(); const plot = h.byClass('source-waveform-plot');
  const pointer = (name, frame, pointerId = 7) => emit(plot, name, { button: 0, pointerId, clientX: sourceWaveformFrameX(frame, 100) });
  pointer('pointerdown', 82); pointer('pointermove', 17); pointer('pointerup', 17);
  assert.equal(h.control('start').value, '17'); assert.equal(h.control('end').value, '82'); assert.equal(plot.captured.size, 0);
  for (const interruption of ['Escape', 'pointercancel', 'lostpointercapture']) {
    pointer('pointerdown', 5); pointer('pointermove', 12);
    if (interruption === 'Escape') emit(plot, 'keydown', { key: 'Escape' }); else pointer(interruption, 12);
    assert.equal(h.control('start').value, '17'); assert.equal(h.control('end').value, '82');
    pointer('pointermove', 90); pointer('pointerup', 90); assert.equal(h.control('end').value, '82');
  }
  pointer('pointerdown', 20); pointer('pointermove', 60, 9); assert.equal(h.control('end').value, '20'); pointer('pointerup', 21);
  assert.equal(h.control('start').value, '20'); assert.equal(h.control('end').value, '21');
  pointer('pointerdown', 1); h.update({ disabled: true }); pointer('pointermove', 90); pointer('pointerup', 90);
  assert.equal(h.byClass('source-waveform-content').hidden, true); assert.equal(plot.captured.size, 0); assert.equal(h.requests.length, 1);
});
test('module has no audio decode/playback, browser persistence, command, or history mutation routes', async () => {
  const source = await readFile(new URL('../web/source_waveform.ts', import.meta.url), 'utf8');
  assert.doesNotMatch(source, /new\s+(?:Audio|AudioContext|OfflineAudioContext)|decodeAudioData|createObjectURL|localStorage|sessionStorage|history\.(?:pushState|replaceState)|\/commands|\/build|\/live|\/artifacts/);
  const paths = [...source.matchAll(/\/api\//g)]; assert.equal(paths.length, 1);
});

function cueSession() {
  const s = session('bugu.sme.web-draft/v3');
  s.draft.policy_sha256 = hash('c');
  s.draft.cue_timing = { schema: 'bugu.sme.exit-cue-timing/v1', sample_rate: 48000, ppq: 960, bpm: 120,
    frames_per_tick: 25, min_tick: 2880, max_tick: 4608,
    states: s.draft.states.map(state => ({ state: state.id, segment: state.segment_id, cue: `${state.id}-exit`, tick: 3840, frame: 96000 })) };
  return s;
}
function cueWaveform(s, index = 0) {
  return waveform(s, index, { frames: 384000, sampleRate: 48000, fileBytes: 44 + 384000 * 2, bucketFrames: 375,
    peaks: Array.from({ length: 1024 }, () => ({ min: -0.5, max: 0.5 })) });
}
function cueHarness(options = {}) {
  const initial = options.initial ?? cueSession(), commands = [];
  const h = harness({ initial, exitCueEditable: true, fetch: async () => Response.json(cueWaveform(initial)),
    applyExitCue: (command, binding) => { commands.push({ command, binding }); }, ...options });
  return { ...h, commands };
}
test('exit Cue projection rounds integer frames to nearest 25-frame tick without clamping bounds', () => {
  for (const [frame, tick, delta] of [[71988, 2880, 12], [72000, 2880, 0], [72012, 2880, -12], [72013, 2881, 12], [96000, 3840, 0], [115200, 4608, 0], [115212, 4608, -12]]) {
    assert.deepEqual(proposeSourceExitCue(frame, 384000), { sourceFrame: frame, tick, frame: tick * 25, deltaFrames: delta });
  }
  for (const frame of [-1, 0, 71987, 115213, 384000, 384001, 72000.5, NaN, Infinity]) assert.throws(() => proposeSourceExitCue(frame, 384000));
  assert.throws(() => proposeSourceExitCue(72013, 72013), /源长度/);
});
test('Cue target requires complete native opt-in timing, unique source ownership and matching authority', () => {
  const valid = cueSession(), wave = cueWaveform(valid);
  assert.deepEqual(sourceExitCue(valid, wave), valid.draft.cue_timing.states[0]);
  const mutations = [s => { delete s.draft.cue_timing; }, s => { s.id = 'other'; }, s => { s.revision++; },
    s => { s.draft.draft_sha256 = hash('d'); }, s => { s.draft.policy_sha256 = 'invalid'; },
    s => { s.draft.cue_timing.schema += 'x'; }, s => { s.draft.cue_timing.sample_rate = 44100; },
    s => { s.draft.cue_timing.ppq = 480; }, s => { s.draft.cue_timing.bpm = 121; }, s => { s.draft.cue_timing.frames_per_tick = 24; },
    s => { s.draft.cue_timing.min_tick = 0; }, s => { s.draft.cue_timing.max_tick++; }, s => { s.draft.cue_timing.extra = true; },
    s => { s.draft.cue_timing.states.pop(); }, s => { s.draft.cue_timing.states[0].frame++; },
    s => { s.draft.cue_timing.states[0].tick = 2879; s.draft.cue_timing.states[0].frame = 2879 * 25; },
    s => { s.draft.cue_timing.states[0].extra = true; }, s => { s.draft.cue_timing.states[0].segment = 'other'; },
    s => { s.draft.cue_timing.states[1] = { ...s.draft.cue_timing.states[0] }; },
    s => { s.draft.cue_timing.states[1].cue = s.draft.cue_timing.states[0].cue; },
    s => { s.draft.states[0].layers[0].sound_id = 'other'; }, s => { s.draft.states[0].layers[0].path = 'other.wav'; },
    s => { s.draft.states[1].layers.push({ ...s.draft.states[0].layers[0] }); },
    s => { s.draft.states[0].layers.push({ ...s.draft.states[0].layers[0] }); }];
  for (const mutate of mutations) { const s = structuredClone(valid); mutate(s); assert.equal(sourceExitCue(s, wave), null, mutate.toString()); }
  assert.equal(sourceExitCue(valid, { ...wave, sampleRate: 44100 }), null);
});
test('waveform selection only proposes; explicit Apply sends one exact bound exit command without optimistic mutation', async () => {
  const h = cueHarness(), before = JSON.stringify(h.model.session); await h.load();
  assert.equal(h.byClass('source-waveform-cue').hidden, false); assert.equal(h.action('apply-exit-cue').disabled, true);
  assert.match(h.byClass('source-waveform-cue-proposal').textContent, /尚未选择/);
  assert.match(text(h.byClass('source-waveform-cue')), /不裁切原始音频.*不修改入口/);
  h.change('end', 84013);
  assert.match(h.byClass('source-waveform-cue-proposal').textContent, /84013 → 3361 tick \/ 84025 样本.*\+12 样本/);
  assert.equal(h.action('apply-exit-cue').disabled, false); assert.equal(h.commands.length, 0);
  assert.notEqual(h.byClass('source-waveform-proposed-cue').getAttribute('d'), '');
  emit(h.action('apply-exit-cue'), 'click'); emit(h.action('apply-exit-cue'), 'click'); await settle();
  assert.deepEqual(h.commands, [{ command: { type: 'set-exit-cue', stateId: '开场', segmentId: 'segment-0', cueId: '开场-exit', expectedTick: 3840,
    tick: 3361, expectedSourceSha256: hash('a'), expectedPolicySha256: hash('c') }, binding: { sessionId: 'session / Ω', revision: 2 } }]);
  assert.equal(JSON.stringify(h.model.session), before); assert.equal(h.requests.length, 1); assert.equal(h.action('apply-exit-cue').disabled, true);
  assert.match(h.byClass('source-waveform-cue-current').textContent, /3840 tick \/ 96000 样本/);
});
test('old drafts and absent server capability retain read-only measurement without upgrading', async () => {
  for (const schema of ['bugu.sme.web-draft/v1', 'bugu.sme.web-draft/v2', 'bugu.sme.web-draft/v3']) {
    const initial = session(schema), h = cueHarness({ initial }), before = JSON.stringify(initial); await h.load();
    h.change('end', 84013); emit(h.action('apply-exit-cue'), 'click');
    assert.equal(h.byClass('source-waveform-cue').hidden, true); assert.equal(h.commands.length, 0); assert.equal(JSON.stringify(initial), before);
    assert.match(h.byClass('source-waveform-range').textContent, /84013/);
  }
  for (const options of [{ exitCueEditable: false }, { applyExitCue: undefined }]) {
    const h = cueHarness(options); await h.load(); h.change('end', 84013); emit(h.action('apply-exit-cue'), 'click');
    assert.equal(h.byClass('source-waveform-cue').hidden, true); assert.equal(h.commands.length, 0);
  }
});
test('out-of-bounds, unchanged and invalid numeric candidates cannot apply; Escape restores the accepted measurement', async () => {
  const h = cueHarness(); await h.load();
  for (const frame of [71987, 115213, 384000]) {
    h.change('end', frame); assert.match(h.byClass('source-waveform-cue-proposal').textContent, /超出允许范围.*不会夹取/);
    assert.equal(h.action('apply-exit-cue').disabled, true); emit(h.action('apply-exit-cue'), 'click');
  }
  h.change('end', 96000); assert.match(h.byClass('source-waveform-cue-proposal').textContent, /相同/); assert.equal(h.action('apply-exit-cue').disabled, true);
  h.change('end', 84012); assert.match(h.byClass('source-waveform-cue-proposal').textContent, /-12 样本/);
  h.change('end', '84012.5'); assert.equal(h.action('apply-exit-cue').disabled, true); emit(h.action('apply-exit-cue'), 'click');
  emit(h.control('end'), 'keydown', { key: 'Escape' }); assert.equal(h.control('end').value, '84012'); assert.equal(h.action('apply-exit-cue').disabled, false);
  assert.equal(h.commands.length, 0);
});
test('pointer proposal is disabled while dragging and interruption restores its previous candidate', async () => {
  const h = cueHarness(); await h.load(); const plot = h.byClass('source-waveform-plot');
  const point = (name, frame) => emit(plot, name, { pointerId: 1, button: 0, clientX: sourceWaveformFrameX(frame, 384000) });
  point('pointerdown', 84013); assert.equal(h.action('apply-exit-cue').disabled, true); emit(h.action('apply-exit-cue'), 'click');
  point('pointerup', 84013); assert.equal(h.control('start').value, '84013'); assert.equal(h.control('end').value, '84013');
  assert.equal(h.action('apply-exit-cue').disabled, false);
  for (const event of ['Escape', 'pointercancel', 'lostpointercapture']) {
    point('pointerdown', 100000); point('pointermove', 110000);
    if (event === 'Escape') emit(plot, 'keydown', { key: 'Escape' }); else point(event, 110000);
    assert.equal(h.control('end').value, '84013'); assert.match(h.byClass('source-waveform-cue-proposal').textContent, /3361 tick/);
  }
  emit(plot, 'keydown', { key: 'ArrowRight' }); assert.equal(h.control('end').value, '84014'); assert.equal(h.commands.length, 0);
});
test('Cue candidate invalidation covers policy, timing, session, capability, close and destroy, with late responses ignored', async () => {
  const changes = [h => { h.model.session.draft.policy_sha256 = hash('d'); }, h => { h.model.session.draft.cue_timing.states[0].tick++; h.model.session.draft.cue_timing.states[0].frame += 25; },
    h => { h.model.session.revision++; }, h => { h.model.session.id = 'other'; }, h => { h.model.session.draft.draft_sha256 = hash('d'); },
    h => { h.model.exitCueEditable = false; }, h => { h.model.disabled = true; }, h => { delete h.model.session.draft.cue_timing; }];
  for (const mutate of changes) {
    const h = cueHarness(); await h.load(); h.change('end', 84013); mutate(h); h.update({}); emit(h.action('apply-exit-cue'), 'click');
    assert.equal(h.commands.length, 0, mutate.toString()); assert.equal(h.byClass('source-waveform-content').hidden, true);
    assert.equal(h.byClass('source-waveform-proposed-cue').getAttribute('d'), '');
  }
  for (const action of ['close', 'destroy']) {
    const h = cueHarness(); await h.load(); h.change('end', 84013);
    if (action === 'destroy') h.handle.destroy(); else emit(h.action('close'), 'click');
    emit(h.action('apply-exit-cue'), 'click'); assert.equal(h.commands.length, 0);
  }
  const pending = deferred(), initial = cueSession(), h = cueHarness({ initial, fetch: () => pending.promise });
  emit(h.action('load'), 'click'); h.model.session.draft.policy_sha256 = hash('d'); h.update({});
  assert.equal(h.requests[0].options.signal.aborted, true); pending.resolve(Response.json(cueWaveform(initial))); await settle();
  assert.equal(h.byClass('source-waveform-content').hidden, true);
});
test('unconfirmed Cue callback is not automatically repeated and cannot overwrite a newer selection session', async () => {
  const pending = deferred(), commands = [], h = cueHarness({ applyExitCue: command => { commands.push(command); return pending.promise; } });
  await h.load(); h.change('end', 84013); emit(h.action('apply-exit-cue'), 'click');
  h.change('end', 84025); emit(h.action('apply-exit-cue'), 'click'); assert.equal(commands.length, 1);
  pending.reject(new Error('unknown')); await settle(); emit(h.action('apply-exit-cue'), 'click'); assert.equal(commands.length, 1);
  assert.match(h.byClass('source-waveform-status').textContent, /未确认.*不会自动重试/);
  const later = deferred(), next = cueHarness({ applyExitCue: () => later.promise }); await next.load(); next.change('end', 84013); emit(next.action('apply-exit-cue'), 'click');
  next.update({ session: null }); const status = next.byClass('source-waveform-status').textContent; later.reject(new Error('old')); await settle();
  assert.equal(next.byClass('source-waveform-status').textContent, status);
});

function musicInput(h,bar,beat,tick){for(const [name,value] of [['music-bar',bar],['music-beat',beat],['music-tick',tick]]){const n=h.control(name);n.value=String(value);emit(n,'input');}}
test('local music coordinate input is an explicit exact proposal, never grid-normalized or auto-applied',async()=>{
 const h=cueHarness(),before=JSON.stringify(h.model.session);await h.load();
 assert.equal(h.byClass('source-waveform-music-controls').hidden,false);assert.match(text(h.root),/不是整首歌曲全局位置/);
 assert.match(h.byClass('source-waveform-cue-current').textContent,/2:1:0/);
 h.change('music-grid','quarter');musicInput(h,1,4,1);
 assert.equal(h.action('apply-exit-cue').disabled,true);emit(h.action('apply-exit-cue'),'click');assert.equal(h.commands.length,0);
 emit(h.action('propose-music-cue'),'click');assert.match(h.byClass('source-waveform-cue-proposal').textContent,/2881 tick \/ 72025 样本/);assert.match(h.byClass('source-waveform-cue-proposal').textContent,/1:4:1.*精确输入，不吸附/);
 h.change('music-grid','sixteenth');assert.match(h.byClass('source-waveform-cue-proposal').textContent,/2881 tick/);
 emit(h.action('apply-exit-cue'),'click');emit(h.action('apply-exit-cue'),'click');await settle();assert.equal(h.commands.length,1);assert.equal(h.commands[0].command.tick,2881);assert.equal(JSON.stringify(h.model.session),before);
});
test('waveform music grids reproject original sample once; half-grid chooses later and out of range never clamps',async()=>{
 const h=cueHarness();await h.load();h.change('end',83999);h.change('music-grid','quarter');
 assert.match(h.byClass('source-waveform-cue-proposal').textContent,/2880 tick \/ 72000 样本/);
 h.change('end',84000);assert.match(h.byClass('source-waveform-cue-proposal').textContent,/3840 tick \/ 96000 样本/);
 h.change('end',80001);h.change('music-grid','eighth');assert.match(h.byClass('source-waveform-cue-proposal').textContent,/3360 tick \/ 84000 样本/);
 h.change('music-grid','sixteenth');assert.match(h.byClass('source-waveform-cue-proposal').textContent,/3120 tick \/ 78000 样本/);
 h.change('music-grid','tick');assert.match(h.byClass('source-waveform-cue-proposal').textContent,/3200 tick \/ 80000 样本/);
 h.change('end',115200);h.change('music-grid','quarter');assert.equal(h.action('apply-exit-cue').disabled,true);assert.match(h.byClass('source-waveform-cue-proposal').textContent,/不会夹取/);
 assert.equal(h.commands.length,0);assert.ok(h.byClass('source-waveform-music-grid').children.length>0);
});
test('invalid music input suppresses previous proposal and exact bounds remain available off coarse grids',async()=>{
 const h=cueHarness();await h.load();h.change('end',84013);
 for(const args of [[0,4,0],[1,5,0],[1,4,960],[1,4,-1],[1,4,'0.5'],[1,1,0],[2,1,769]]){
  musicInput(h,...args);emit(h.action('propose-music-cue'),'click');assert.equal(h.action('apply-exit-cue').disabled,true);emit(h.action('apply-exit-cue'),'click');
 }
 assert.equal(h.commands.length,0);h.change('music-grid','quarter');musicInput(h,2,1,768);emit(h.action('propose-music-cue'),'click');assert.match(h.byClass('source-waveform-cue-proposal').textContent,/4608 tick \/ 115200 样本/);assert.equal(h.action('apply-exit-cue').disabled,false);
});
test('music controls require exact Cue profile and do not upgrade constant-tempo Stinger or sidechain drafts',async()=>{
 const changes=[s=>s.draft.constant_tempo={},s=>s.draft.constant_tempo_stinger_edit={},s=>s.draft.stinger_overlay={},s=>s.draft.fixed_sidechain={},s=>s.draft.cue_timing.bpm=128,s=>s.draft.cue_timing.meter_numerator=3];
 for(const change of changes){const s=cueSession();change(s);const h=cueHarness({initial:s});await h.load();assert.equal(h.byClass('source-waveform-music-controls').hidden,true);musicInput(h,1,4,1);emit(h.action('propose-music-cue'),'click');assert.equal(h.commands.length,0);}
});
test('music proposal loses ownership on edit undo save reopen lock operation and source change',async()=>{
 const changes=[h=>h.model.session.projectId='saved-copy',h=>h.model.session.draft.plan_sha256=hash('9'),h=>h.model.session.draft.authority_sha256=hash('8'),h=>h.model.session.revision++,h=>h.model.session.draft.policy_sha256=hash('e'),h=>h.model.session.draft.draft_sha256=hash('f'),h=>h.model.session.id='reopened',h=>h.model.session.locked=true,h=>h.model.session.operationId='pending',h=>h.model.disabled=true,h=>h.model.exitCueEditable=false];
 for(const change of changes){const h=cueHarness();await h.load();musicInput(h,1,4,1);emit(h.action('propose-music-cue'),'click');change(h);h.update({});emit(h.action('apply-exit-cue'),'click');assert.equal(h.commands.length,0);assert.equal(h.byClass('source-waveform-content').hidden,true);}
 const h=cueHarness();await h.load();musicInput(h,1,4,1);emit(h.action('propose-music-cue'),'click');h.change('layer',h.control('layer').children[1].value);emit(h.action('apply-exit-cue'),'click');assert.equal(h.commands.length,0);
});
test('existing non-grid Cue is not quantized; explicit cancel clears manual proposal without altering source selection',async()=>{
 const s=cueSession();s.draft.cue_timing.states[0].tick=3361;s.draft.cue_timing.states[0].frame=84025;
 const h=cueHarness({initial:s});await h.load();h.change('music-grid','quarter');
 assert.match(h.byClass('source-waveform-cue-current').textContent,/3361 tick/);assert.match(h.byClass('source-waveform-cue-current').textContent,/1:4:481/);assert.equal(h.action('apply-exit-cue').disabled,true);
 musicInput(h,2,1,10);emit(h.action('propose-music-cue'),'click');assert.equal(h.action('apply-exit-cue').disabled,false);
 emit(h.action('cancel-music-cue'),'click');assert.equal(h.action('apply-exit-cue').disabled,true);assert.equal(h.control('music-bar').value,'');assert.equal(h.control('end').value,'384000');assert.equal(h.commands.length,0);
});
