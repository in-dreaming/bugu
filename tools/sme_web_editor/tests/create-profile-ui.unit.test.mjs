// Production new-project UI state and HTTP intent, not browser layout/native proof.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { LivePlayer } from '../web/live.ts';
import { canResubmitPending } from '../web/recovery.ts';

const html = await readFile(new URL('../web/index.html', import.meta.url), 'utf8');
class Element {
  constructor(tag = 'div') {
    this.tag = tag; this.children = []; this.hidden = false; this.disabled = false;
    this._value = null; this.open = false; this.showCount = 0; this.dataset = {};
    this.events = new Map(); this.classList = { add() {}, remove() {}, toggle() {} };
    this.style = { setProperty() {} }; this.attributes = new Map();
  }
  get value() { return this._value ?? (this.tag === 'select' ? this.children[0]?.value ?? '' : ''); }
  set value(value) { this._value = this.tag === 'select' && !this.children.some(option => option.value === value) ? '' : value; }
  get options() { return this.children; }
  append(...children) { this.children.push(...children); }
  replaceChildren(...children) { this.children = children; this._value = null; }
  addEventListener(type, handler, options = {}) { const list = this.events.get(type) ?? []; list.push({ handler, once: options.once }); this.events.set(type, list); }
  emit(type, extra = {}) {
    const event = { type, target: this, preventDefault() {}, ...extra };
    for (const listener of [...(this.events.get(type) ?? [])]) {
      if (listener.once) this.events.set(type, this.events.get(type).filter(value => value !== listener));
      listener.handler(event);
    }
  }
  dispatchEvent(event) { this.emit(event.type, event); return true; }
  querySelectorAll(selector) { return this.children.flatMap(child => [...(selector.split(',').includes(child.tag) ? [child] : []), ...child.querySelectorAll(selector)]); }
  setAttribute(name, value) { this.attributes.set(name, value); }
  removeAttribute(name) { this.attributes.delete(name); }
  getAttribute(name) { return this.attributes.get(name) ?? null; }
  setCustomValidity(message) { this.validationMessage = message; }
  reportValidity() {} pause() {} load() {} focus() { this.focused = true; } select() {}
  showModal() { assert.equal(this.open, false, 'a dialog must not be reopened while open'); this.open = true; this.showCount++; }
  close(value) { if (value !== undefined) this.returnValue = value; if (!this.open) return; this.open = false; this.emit('close'); }
  escape() { this.emit('cancel'); this.close(); }
}
class Option extends Element {
  constructor(text, value) { super('option'); this.textContent = text; this.value = value; }
}
const routeSource = stripTypeScriptTypes(await readFile(new URL('../web/route_audition.ts', import.meta.url), 'utf8'), { mode: 'strip' }).replace(/^import .*;\s*$/gm, '').replace(/^export /gm, '');
const source = routeSource + '\n' + stripTypeScriptTypes(await readFile(new URL('../web/app.ts', import.meta.url), 'utf8'), { mode: 'strip' })
  .replace(/^import .*;\s*$/gm, '')
  .replace('void initialize();', `globalThis.app = {
    initialize, setSession, showCreate, refreshProjectChoices, render, submitPending,
    getPending: () => pending, getSession: () => session,
    busy: value => { loading = value; render(); },
    forgetRecovery: () => { recovery = null; recoveryUnavailable = true; }
  };`);
const ok = value => ({ ok: true, json: async () => value });
const rejected = (status = 400) => ({ ok: false, status, json: async () => ({ error: { code: 'unsupported_profile', message: 'Unsupported creation profile.' } }) });
const settle = () => new Promise(resolve => setTimeout(resolve, 0));
function deferred() { let resolve; const promise = new Promise(done => { resolve = done; }); return { promise, resolve }; }
async function harness({ capabilities = {}, recipes = [{ id: 'recipe-v1', name: 'Registered V1' }, { id: 'recipe-v2', name: 'Registered V2' }], fetchCreate = async () => rejected() } = {}) {
  const elements = new Map();
  for (const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g)) elements.set(match[2], new Element(match[1]));
  for (const match of html.match(/<select id="create-profile"[\s\S]+?<\/select>/)[0].matchAll(/<option value="([^"]+)"([^>]*)>([^<]+)<\/option>/g)) {
    const option = new Option(match[3], match[1]); option.disabled = match[2].includes('disabled'); elements.get('create-profile').append(option);
    if (match[2].includes('selected')) elements.get('create-profile').value = match[1];
  }
  const requests = [], values = new Map(); let id = 0, recoveryRead = async () => ok({ instanceId: 'launch', scope: 'current-server', sessions: [], warnings: [], active: null });
  const bootstrap = { projects: [], recipes, capabilities: { explicitGraphV3: true, graphBuildV3: false, maxActions: 15, maxGenerations: 8, ...capabilities }, limits: {} };
  const context = vm.createContext({
    mountMediaCatalog: () => ({ update() {}, destroy() {}, stopPlayback() {} }), mountSourceWaveform: () => ({ update() {}, destroy() {} }), mountGraphCanvas: () => ({ update() {}, destroy() {} }),
    LivePlayer, canResubmitPending, Event, console, URLSearchParams, URL, AbortController, TextEncoder, crypto: { randomUUID: () => `request-${++id}` }, setTimeout,
    document: { getElementById: key => elements.get(key), createElement: tag => new Element(tag), createTextNode: text => Object.assign(new Element(), { textContent: text }), addEventListener() {} },
    Option, window: { location: { hash: '#token=test', pathname: '/', search: '' }, addEventListener() {}, setTimeout }, history: { state: null, replaceState() {} },
    sessionStorage: { getItem: key => values.get(key) ?? null, setItem: (key, value) => values.set(key, value), removeItem: key => values.delete(key) },
    fetch: async (url, options) => {
      requests.push({ url, options });
      if (url === '/api/bootstrap') return ok(bootstrap);
      if (url === '/api/recovery') return recoveryRead();
      if (url === '/api/projects/create') return fetchCreate(options);
      return rejected(404);
    },
  });
  vm.runInContext(source, context); await context.app.initialize();
  return { app: context.app, elements, requests, values, bootstrap, recoveryRead: value => { recoveryRead = value; },
    element: id => elements.get(id), change(id, value) { elements.get(id).value = value; elements.get(id).emit('change'); },
    submit() { elements.get('create-form').emit('submit'); }, posts: () => requests.filter(value => value.options.method === 'POST') };
}
function session(overrides = {}) {
  return { id: 'session-a', projectId: 'original', projectName: 'Original', projectLocation: null, revision: 1, actionCount: 0, maxActions: 15, generation: 0, locked: false, saved: false, artifact: null, validation: { status: 'not_run' },
    draft: { schema: 'bugu.sme.web-draft/v1', scenes: [], dirty: false, document_revision: 1, draft_sha256: 'a'.repeat(64), base_project_sha256: 'a'.repeat(64) }, ...overrides };
}
async function prepare(h, profile = 'recipe') { await h.app.showCreate(); h.change('create-profile', profile); h.element('create-name').value = 'my-project'; }

test('creation selector is accessible, defaults explicitly to recipe and contains no path/policy/upload inputs', () => {
  const dialog = html.match(/<dialog id="create-dialog"[\s\S]+?<\/dialog>/)[0];
  assert.match(dialog, /for="create-profile"/); assert.match(dialog, /aria-describedby="create-profile-hint"/);
  assert.match(dialog, /<option value="recipe" selected>保持配方 V1\/V2/);
  assert.match(dialog, /id="create-profile-hint"[^>]*aria-live="polite"/);
  assert.match(dialog, /不转换或修改当前项目/); assert.match(dialog, /创建后固定/);
  assert.doesNotMatch(dialog, /type="file"|name="(?:path|policy|policyProfile)"/);
});

test('old server or absent/false/nonboolean graphCreateV3 cannot enable new profiles via explicitGraphV3', async () => {
  for (const graphCreateV3 of [undefined, false, 'true', 1]) {
    const h = await harness({ capabilities: { graphCreateV3, explicitGraphV3: true, graphBuildV3: true } });
    await prepare(h);
    assert.equal(h.element('create-profile').value, 'recipe');
    assert.equal(h.element('confirm-create').disabled, false);
    for (const option of h.element('create-profile').options.slice(1)) assert.equal(option.disabled, true);
    for (const profile of ['graph-v3', 'graph-cue-v3']) { h.change('create-profile', profile); h.submit(); }
    await settle(); assert.equal(h.posts().length, 0);
    assert.equal(h.element('create-dialog').open, true); assert.match(h.element('create-error').textContent, /不可用/);
  }
});

test('legacy creation has exact historical body, with no profile field even when graph creation is enabled', async () => {
  for (const graphCreateV3 of [undefined, true]) {
    const h = await harness({ capabilities: { graphCreateV3 } }); await prepare(h);
    h.change('recipe-select', 'recipe-v2'); h.submit(); await settle();
    assert.deepEqual(JSON.parse(h.posts()[0].options.body), { recipeId: 'recipe-v2', name: 'my-project', requestId: 'request-1' });
    assert.equal(h.element('create-dialog').open, false);
  }
});

test('both explicit graph profiles send only whitelisted profile and registered recipe, independent of build/edit capabilities', async () => {
  for (const profile of ['graph-v3', 'graph-cue-v3']) {
    const h = await harness({ capabilities: { graphCreateV3: true, explicitGraphV3: false, graphBuildV3: false } });
    await prepare(h, profile); assert.equal(h.element('confirm-create').disabled, false);
    assert.match(h.element('create-profile-hint').textContent, /尚未启用 V3 构建运行能力/);
    h.submit(); await settle();
    assert.deepEqual(JSON.parse(h.posts()[0].options.body), { recipeId: 'recipe-v1', name: 'my-project', profile, requestId: 'request-1' });
  }
});

test('Cue copy states the bounded native timing and fixed 120 BPM without promising a generic timeline', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true, graphBuildV3: true } }); await prepare(h, 'graph-cue-v3');
  const copy = h.element('create-profile-hint').textContent;
  for (const expected of ['2880–4608 tick', '120 BPM', '960 PPQ', '48 kHz', '25 帧/tick', '不是自由速度或通用时间线', '另存并构建 WAV']) assert.ok(copy.includes(expected));
});

test('Cancel, native Escape and close invalidate the form and never send a queued submit', async () => {
  for (const dismiss of [h => h.element('cancel-create').emit('click'), h => h.element('create-dialog').escape(), h => h.element('create-dialog').close()]) {
    const h = await harness({ capabilities: { graphCreateV3: true } }); await prepare(h, 'graph-v3');
    dismiss(h); h.submit(); await settle(); assert.equal(h.posts().length, 0); assert.equal(h.element('create-dialog').open, false);
  }
});

test('repeated open and Enter/click submit produce one dialog and one request even after an immediate rejection', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } });
  await Promise.all([h.app.showCreate(), h.app.showCreate(), h.app.showCreate()]);
  assert.equal(h.element('create-dialog').showCount, 1);
  h.element('create-name').value = 'my-project'; h.change('create-profile', 'graph-cue-v3');
  h.submit(); h.submit(); await settle(); h.submit(); await settle();
  assert.equal(h.posts().length, 1); assert.equal(h.app.getPending(), null);
});

test('cancel/reopen preserves explicit profile and recipe; refreshing choices does not silently select another recipe', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } }); await prepare(h, 'graph-cue-v3'); h.change('recipe-select', 'recipe-v2');
  h.element('cancel-create').emit('click'); h.app.refreshProjectChoices(); await h.app.showCreate();
  assert.equal(h.element('create-profile').value, 'graph-cue-v3'); assert.equal(h.element('recipe-select').value, 'recipe-v2'); assert.equal(h.element('create-name').value, '');
  h.bootstrap.recipes = [{ id: 'recipe-v1', name: 'Still registered' }]; h.app.refreshProjectChoices();
  assert.equal(h.element('recipe-select').value, ''); assert.equal(h.element('confirm-create').disabled, true);
  h.element('create-name').value = 'valid-name'; h.submit(); assert.equal(h.posts().length, 0);
});

test('a newer session or revision invalidates the open form; reopening binds the new session without converting it', async () => {
  for (const next of [session({ id: 'session-b' }), session({ revision: 2 })]) {
    const h = await harness({ capabilities: { graphCreateV3: true } }); const original = session(); h.app.setSession(original);
    await prepare(h, 'graph-v3'); h.app.setSession(next);
    assert.equal(h.element('confirm-create').disabled, true); h.submit(); assert.equal(h.posts().length, 0);
    assert.match(h.element('create-error').textContent, /工作副本已变化/);
    h.element('cancel-create').emit('click'); await prepare(h, 'graph-v3'); h.submit(); await settle();
    assert.equal(h.posts().length, 1); assert.equal(h.app.getSession(), next);
    assert.equal(original.draft.schema, 'bugu.sme.web-draft/v1'); assert.equal(next.draft.schema, 'bugu.sme.web-draft/v1');
  }
});

test('new project never infers a graph profile from the current graph session or opening a different project', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } });
  const graph = session({ draft: { schema: 'bugu.sme.web-draft/v3', dirty: false, states: [], edges: [], route: { state_ids: [], edge_ids: [] }, draft_sha256: 'c'.repeat(64), policy_sha256: 'd'.repeat(64) } });
  h.app.setSession(graph); await h.app.showCreate(); assert.equal(h.element('create-profile').value, 'recipe');
  h.element('cancel-create').emit('click'); h.app.setSession(session()); await h.app.showCreate(); assert.equal(h.element('create-profile').value, 'recipe');
  assert.equal(h.posts().length, 0);
});

test('dirty-leave confirmation cannot open twice or authorize creating from a newer session', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } }); const dirty = session(); dirty.draft.dirty = true; h.app.setSession(dirty);
  const opening = h.app.showCreate(); await h.app.showCreate(); assert.equal(h.element('confirm-dialog').showCount, 1);
  h.app.setSession(session({ id: 'newer' })); h.element('confirm-dialog').close('confirm'); await opening;
  assert.equal(h.element('create-dialog').open, false); assert.equal(h.posts().length, 0);
});

test('busy, locked, missing recipe and stale capability states reject submissions without fallback', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } }); await prepare(h, 'graph-v3');
  h.app.busy(true); h.submit(); assert.equal(h.posts().length, 0); assert.equal(h.element('confirm-create').disabled, true); h.app.busy(false);
  h.bootstrap.capabilities.graphCreateV3 = false; h.app.render(); h.submit(); assert.equal(h.posts().length, 0);
  assert.equal(h.element('create-profile').value, 'graph-v3'); assert.equal(h.element('confirm-create').disabled, true);
  h.element('cancel-create').emit('click'); await h.app.showCreate(); assert.equal(h.element('create-profile').value, 'graph-v3');
  h.change('create-profile', 'recipe'); h.element('create-name').value = 'valid-name'; h.submit(); await settle();
  assert.equal(h.posts().length, 1); assert.equal(Object.hasOwn(JSON.parse(h.posts()[0].options.body), 'profile'), false);
  const locked = await harness({ capabilities: { graphCreateV3: true } }); locked.app.setSession(session({ locked: true })); await locked.app.showCreate(); assert.equal(locked.element('create-dialog').open, false);
});

test('invalid name, an injected profile and an unregistered recipe never cross the browser boundary', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } }); await prepare(h);
  for (const name of ['', ' invalid', 'invalid ', '../outside', 'a'.repeat(49)]) { h.element('create-name').value = name; h.submit(); }
  h.element('create-name').value = 'valid';
  h.element('create-profile').append(new Option('Unknown', 'unsafe')); h.change('create-profile', 'unsafe'); h.submit();
  h.change('create-profile', 'recipe'); h.element('recipe-select').append(new Option('Unregistered', 'unregistered')); h.change('recipe-select', 'unregistered'); h.submit();
  assert.equal(h.posts().length, 0); assert.equal(h.element('create-dialog').open, true);
});

test('session changes while recovery identity is awaited abort creation before sending any POST', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } }); h.app.setSession(session()); await prepare(h, 'graph-v3');
  const read = deferred(); h.app.forgetRecovery(); h.recoveryRead(() => read.promise);
  h.submit(); h.app.setSession(session({ id: 'newer-during-read' }));
  read.resolve(ok({ instanceId: 'launch', sessions: [], warnings: [], active: null })); await settle();
  assert.equal(h.posts().length, 0); assert.equal(h.app.getPending(), null); assert.match(h.element('notice-text').textContent, /未发送创建请求/);
});

test('a server rejection never retries a graph create as legacy', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true }, fetchCreate: async () => rejected(400) }); await prepare(h, 'graph-cue-v3');
  h.submit(); await settle(); h.element('retry-operation').emit('click'); await settle();
  assert.equal(h.posts().length, 1); assert.equal(h.app.getPending(), null); assert.match(h.element('notice-text').textContent, /Unsupported creation profile/);
});

test('uncertain graph create preserves the exact profile and request id for same-instance retry', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true }, fetchCreate: async () => rejected(503) }); await prepare(h, 'graph-cue-v3');
  h.submit(); await settle(); h.submit(); assert.equal(h.posts().length, 1); assert.equal(h.app.getPending().uncertain, true);
  const original = h.posts()[0].options.body; await h.app.submitPending(); await settle();
  assert.equal(h.posts().length, 2); assert.equal(h.posts()[1].options.body, original);
  assert.equal(JSON.parse(original).profile, 'graph-cue-v3');
});

test('cancelling or escaping dirty-leave confirmation leaves the current project and create form untouched', async () => {
  for (const close of [dialog => dialog.close('cancel'), dialog => dialog.escape()]) {
    const h = await harness({ capabilities: { graphCreateV3: true } }); const dirty = session(); dirty.draft.dirty = true; h.app.setSession(dirty);
    const opening = h.app.showCreate(); close(h.element('confirm-dialog')); await opening;
    assert.equal(h.element('create-dialog').open, false); assert.equal(h.app.getSession(), dirty); assert.equal(h.posts().length, 0);
    assert.equal(h.element('create-profile').value, 'recipe');
  }
});

test('a new busy operation during dirty-leave confirmation prevents opening a stale creation flow', async () => {
  const h = await harness({ capabilities: { graphCreateV3: true } }); const dirty = session(); dirty.draft.dirty = true; h.app.setSession(dirty);
  const opening = h.app.showCreate(); h.app.busy(true); h.element('confirm-dialog').close('confirm'); await opening;
  assert.equal(h.element('create-dialog').open, false); assert.equal(h.posts().length, 0);
});

test('no registered recipe disables creating even when graph creation is enabled', async () => {
  const h = await harness({ recipes: [], capabilities: { graphCreateV3: true } });
  assert.equal(h.element('new-project').disabled, true); await h.app.showCreate(); h.submit();
  assert.equal(h.element('create-dialog').open, false); assert.equal(h.posts().length, 0);
});
