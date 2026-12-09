// Production canvas, pure geometry and DOM event dispatch. Not real browser/native evidence.
import test from 'node:test';
import assert from 'node:assert/strict';
import { mountGraphCanvas, clampGraphZoom, graphZoomScroll, graphContentBounds, graphFitView, GRAPH_VIEWPORT } from '../web/graph_canvas.ts';

class Element {
  constructor(tag, document) {
    this.tag = tag; this.ownerDocument = document; this.children = []; this.parentNode = null; this.events = new Map(); this.attributes = new Map();
    this.dataset = {}; this.style = {}; this.hidden = false; this.disabled = false; this.value = ''; this.textContent = ''; this.className = '';
    this.scrollLeft = 0; this.scrollTop = 0; this.clientWidth = 800; this.clientHeight = 400; this.clientLeft = 1; this.clientTop = 1;
    this.captured = new Set();
    this.classList = { add: name => this.classList.toggle(name, true), remove: name => this.classList.toggle(name, false),
      toggle: (name, enabled) => { const classes = new Set(this.className.split(' ').filter(Boolean)); if (enabled ?? !classes.has(name)) classes.add(name); else classes.delete(name); this.className = [...classes].join(' '); } };
  }
  append(...children) { for (const child of children) { child.parentNode = this; this.children.push(child); } }
  replaceChildren(...children) { for (const child of this.children) child.parentNode = null; this.children = []; this.append(...children); }
  remove() { if (this.parentNode) this.parentNode.children = this.parentNode.children.filter(child => child !== this); this.parentNode = null; }
  addEventListener(name, handler) { if (!this.events.has(name)) this.events.set(name, []); this.events.get(name).push(handler); }
  setAttribute(key, value) { this.attributes.set(key, String(value)); }
  getAttribute(key) { return this.attributes.get(key) ?? null; }
  closest(selector) { const tags = selector.split(',').map(s => s.trim()); if (tags.includes(this.tag) || tags.includes('[role="button"]') && this.getAttribute('role') === 'button') return this; return this.parentNode?.closest(selector) ?? null; }
  reportValidity() { return true; }
  getBoundingClientRect() { return { left: 10, top: 20, width: this.clientWidth, height: this.clientHeight }; }
  focus() { this.ownerDocument.activeElement = this; }
  setPointerCapture(id) { this.captured.add(id); }
  hasPointerCapture(id) { return this.captured.has(id); }
  releasePointerCapture(id) { this.captured.delete(id); emit(this, 'lostpointercapture', { pointerId: id }); }
}
function emit(node, name, values = {}) {
  const event = { target: node, button: 0, pointerId: 7, clientX: 100, clientY: 100, prevented: false, stopped: false,
    preventDefault() { this.prevented = true; }, stopPropagation() { this.stopped = true; }, ...values };
  for (let current = node; current; current = current.parentNode) { for (const handler of current.events.get(name) || []) handler(event); if (event.stopped) break; }
  return event;
}
const flatten = node => [node, ...node.children.flatMap(flatten)];
const settle = () => new Promise(resolve => setImmediate(resolve));
function harness(options = {}) {
  const document = { createElement: tag => new Element(tag, document), createElementNS: (_namespace, tag) => new Element(tag, document) };
  const container = new Element('main', document), calls = [];
  const model = { disabled: false, layoutEditable: true, contextKey: 'session:1', positions: { a: { x: 100, y: 100 }, b: { x: 1500, y: 1000 } },
    draft: { schema: 'bugu.sme.web-draft/v3', draft_sha256: 'a'.repeat(64), policy_sha256: 'b'.repeat(64), document_revision: 1,
      states: ['a', 'b'].map(id => ({ id, name: `State ${id}`, layers: [{ id: `${id}-track`, name: 'Track' }] })),
      edges: [{ id: 'ab', from: 'a', to: 'b' }], initial_state: 'a', route: { edge_ids: ['ab'], state_ids: ['a', 'b'] } }, ...options };
  const handle = mountGraphCanvas(container, model, Object.fromEntries(['selectState', 'selectEdge', 'moveNode', 'connect', 'retarget'].map(name => [name, (...args) => { calls.push({ name, args }); }])));
  const byClass = name => flatten(container).find(node => node.className.split(' ').includes(name));
  const action = name => flatten(container).find(node => node.dataset.graphAction === name);
  const node = id => flatten(container).find(node => node.dataset.stateId === id);
  return { model, handle, calls, container, document, byClass, action, node, viewport: byClass('graph-canvas-viewport'),
    update(changes) { Object.assign(model, changes); handle.update({ ...model }); } };
}
const mutations = h => h.calls.filter(call => !call.name.startsWith('select'));
const zoomText = h => h.byClass('graph-canvas-zoom').textContent;

test('bounded zoom and anchor preservation remain finite and reversible away from scroll edges', () => {
  for (const [input, expected] of [[NaN, 1], [Infinity, 1], [-1, .05], [0, .05], [.25, .25], [9, 2]]) assert.equal(clampGraphZoom(input), expected);
  const scroll = { x: 400, y: 200 }, anchor = { x: 320, y: 180 };
  const next = graphZoomScroll(scroll, anchor, .5, 1.5);
  assert.deepEqual(next, { x: 1840, y: 960 }); assert.deepEqual(graphZoomScroll(next, anchor, 1.5, .5), scroll);
  assert.deepEqual(graphZoomScroll({ x: 0, y: 0 }, anchor, 1, .5), { x: 0, y: 0 });
});
test('bounds and Fit include extreme authored nodes, dimensions and curve margins without mutating positions', () => {
  const points = [{ x: 0, y: 0 }, { x: 4096, y: 4096 }], before = JSON.stringify(points);
  const bounds = graphContentBounds(points); assert.deepEqual(bounds, { left: 0, top: 0, width: 4440, height: 4356 });
  for (const size of [{ x: 800, y: 400 }, { x: 320, y: 330 }]) {
    const fit = graphFitView(bounds, size); assert.ok(fit.zoom >= .05 && fit.zoom <= 1);
    assert.ok(bounds.width * fit.zoom <= size.x); assert.ok(bounds.height * fit.zoom <= size.y);
    assert.ok(fit.scroll.x >= 0 && fit.scroll.y >= 0);
  }
  assert.equal(JSON.stringify(points), before); assert.equal(graphFitView(bounds, { x: 0, y: 0 }).zoom, .05);
  assert.deepEqual(graphContentBounds([]), { left: 0, top: 0, width: 960, height: 410 });
});
test('view controls, zoom limits and Fit never mutate document, positions or command callbacks', () => {
  const h = harness(), before = JSON.stringify(h.model);
  assert.equal(zoomText(h), '100%'); assert.equal(h.action('focus-selection').disabled, true);
  for (let i = 0; i < 15; i++) emit(h.action('zoom-out'), 'click'); assert.equal(zoomText(h), '5%'); assert.equal(h.action('zoom-out').disabled, true);
  for (let i = 0; i < 15; i++) emit(h.action('zoom-in'), 'click'); assert.equal(zoomText(h), '200%'); assert.equal(h.action('zoom-in').disabled, true);
  emit(h.action('fit-view'), 'click'); assert.match(zoomText(h), /^\d+%$/); assert.ok(parseInt(zoomText(h)) < 100);
  emit(h.action('reset-view'), 'click'); assert.equal(zoomText(h), '100%'); assert.match(h.byClass('graph-canvas-status').textContent, /画布缩放 100%/);
  assert.equal(JSON.stringify(h.model), before); assert.deepEqual(h.calls, []);
});
test('scaled drag converts screen plus scroll deltas once, while keyboard steps remain authored units', async () => {
  for (const clicks of [1, 2, 3]) {
    const h = harness(); for (let i = 0; i < clicks; i++) emit(h.action('zoom-out'), 'click'); const zoom = parseInt(zoomText(h)) / 100;
    const node = h.node('a'); emit(node, 'pointerdown'); h.viewport.scrollLeft += 10; h.viewport.scrollTop += 5;
    emit(node, 'pointermove', { clientX: 120, clientY: 110 }); emit(node, 'pointerup', { clientX: 120, clientY: 110 }); await settle();
    assert.deepEqual(mutations(h), [{ name: 'moveNode', args: ['a', Math.round(100 + 30 / zoom), Math.round(100 + 15 / zoom)] }]);
    assert.deepEqual(h.model.positions.a, { x: 100, y: 100 }); assert.equal(node.captured.size, 0);
    const fresh = harness(); emit(fresh.action('zoom-out'), 'click'); emit(fresh.node('a'), 'keydown', { key: 'ArrowRight' }); await settle();
    assert.deepEqual(mutations(fresh), [{ name: 'moveNode', args: ['a', 108, 100] }]);
  }
});
test('screen drag threshold and non-primary/foreign pointers cannot produce unintended moves', async () => {
  const h = harness(); emit(h.action('zoom-out'), 'click'); emit(h.action('zoom-out'), 'click');
  const node = h.node('a');
  for (const values of [{ button: 2 }, { isPrimary: false }]) { emit(node, 'pointerdown', values); emit(node, 'pointermove', { clientX: 180 }); emit(node, 'pointerup'); }
  emit(node, 'pointerdown'); emit(node, 'pointermove', { clientX: 103 }); emit(node, 'pointercancel', { pointerId: 99 });
  assert.equal(node.captured.size, 1); emit(node, 'pointerup'); await settle(); assert.deepEqual(mutations(h), []);
  emit(node, 'pointerdown'); emit(node, 'pointermove', { clientX: 200, pointerId: 99 }); emit(node, 'pointerup', { pointerId: 99 });
  assert.equal(node.captured.size, 1); emit(node, 'pointercancel'); assert.equal(node.captured.size, 0);
});
test('Escape, cancelled capture, zoom, revision and lost capability discard transient node moves', async () => {
  for (const cancel of ['Escape', 'pointercancel', 'lostpointercapture', 'zoom', 'revision', 'disabled', 'capability', 'destroy']) {
    const h = harness(), node = h.node('a'); emit(node, 'pointerdown'); emit(node, 'pointermove', { clientX: 170 });
    if (cancel === 'Escape') emit(node, 'keydown', { key: 'Escape' });
    else if (cancel === 'zoom') emit(h.action('zoom-out'), 'click');
    else if (cancel === 'revision') h.update({ contextKey: 'session:2' });
    else if (cancel === 'disabled') h.update({ disabled: true });
    else if (cancel === 'capability') h.update({ layoutEditable: false });
    else if (cancel === 'destroy') h.handle.destroy();
    else emit(node, cancel);
    emit(node, 'pointerup'); await settle(); assert.deepEqual(mutations(h), [], cancel); assert.equal(node.captured.size, 0, cancel);
  }
});
test('background pan uses pixels, ignores wrong pointers and interactive descendants, and never edits', () => {
  const h = harness(), v = h.viewport; v.scrollLeft = 300; v.scrollTop = 200;
  emit(v, 'pointerdown'); emit(v, 'pointermove', { clientX: 50, clientY: 80, pointerId: 99 }); assert.equal(v.scrollLeft, 300);
  emit(v, 'pointermove', { clientX: 50, clientY: 80 }); assert.equal(v.scrollLeft, 350); assert.equal(v.scrollTop, 220); emit(v, 'pointerup'); assert.equal(v.captured.size, 0);
  for (const values of [{ button: 2 }, { pointerType: 'touch' }, { isPrimary: false }]) { emit(v, 'pointerdown', values); assert.equal(v.captured.size, 0); }
  emit(h.byClass('graph-canvas-edge-hit'), 'pointerdown'); assert.equal(v.captured.size, 0);
  emit(h.node('a').children[0].children[0], 'pointerdown'); assert.equal(v.captured.size, 0); emit(h.node('a'), 'pointercancel');
  assert.deepEqual(mutations(h), []);
});
test('pan interruption restores its origin; completed pan survives harmless snapshot updates', () => {
  for (const cancel of ['Escape', 'pointercancel', 'lostpointercapture', 'revision']) {
    const h = harness(), v = h.viewport; v.scrollLeft = 300; v.scrollTop = 200;
    emit(v, 'pointerdown'); emit(v, 'pointermove', { clientX: 40, clientY: 30 });
    if (cancel === 'Escape') emit(v, 'keydown', { key: 'Escape' });
    else if (cancel === 'revision') h.update({ contextKey: 'session:2' }); else emit(v, cancel);
    assert.equal(v.scrollLeft, 300, cancel); assert.equal(v.scrollTop, 200, cancel); assert.equal(v.captured.size, 0);
    emit(v, 'pointermove', { clientX: 10 }); emit(v, 'pointerup'); assert.equal(v.scrollLeft, 300);
  }
  const h = harness(); emit(h.action('zoom-out'), 'click'); h.viewport.scrollLeft = 123; h.update({ selectedStateId: 'b' });
  assert.equal(zoomText(h), '75%'); assert.equal(h.viewport.scrollLeft, 123);
});
test('focus selected is usable in read-only/busy graphs and does not change selection or source', () => {
  for (const options of [{ layoutEditable: false }, { disabled: true }]) {
    const h = harness(options); h.update({ selectedStateId: 'b' }); emit(h.action('fit-view'), 'click'); emit(h.action('focus-selection'), 'click');
    assert.equal(zoomText(h), '100%'); assert.equal(h.document.activeElement, h.node('b'));
    assert.equal(h.viewport.scrollLeft, 1256); assert.equal(h.viewport.scrollTop, 914); assert.deepEqual(h.calls, []);
    h.update({ selectedStateId: null, selectedEdgeId: 'ab' }); assert.equal(h.action('focus-selection').disabled, true);
  }
});
test('viewport-only shortcuts pan and zoom; native fields, nodes, modifiers and composition retain their keys', () => {
  const h = harness(), v = h.viewport; emit(v, 'keydown', { key: 'ArrowRight' }); assert.equal(v.scrollLeft, GRAPH_VIEWPORT.panStep);
  emit(v, 'keydown', { key: 'ArrowDown', shiftKey: true }); assert.equal(v.scrollTop, GRAPH_VIEWPORT.panStep * 4);
  emit(v, 'keydown', { key: '-' }); assert.equal(zoomText(h), '75%'); emit(v, 'keydown', { key: '0' }); assert.equal(zoomText(h), '100%');
  for (const extra of [{ ctrlKey: true }, { metaKey: true }, { altKey: true }, { isComposing: true }]) assert.equal(emit(v, 'keydown', { key: '-', ...extra }).prevented, false);
  const field = flatten(h.container).find(node => node.tag === 'input'); assert.equal(emit(field, 'keydown', { key: '-' }).prevented, false); assert.equal(zoomText(h), '100%');
  assert.deepEqual(mutations(h), []);
});
test('wheel zoom is explicitly modified, anchored at pointer and prevents only handled wheel events', () => {
  const h = harness(), v = h.viewport; v.scrollLeft = 300; v.scrollTop = 200;
  assert.equal(emit(v, 'wheel', { deltaY: -1 }).prevented, false); assert.equal(zoomText(h), '100%');
  assert.equal(emit(v, 'wheel', { ctrlKey: true, deltaY: -100, clientX: 111, clientY: 121 }).prevented, true);
  assert.equal(zoomText(h), '122%'); assert.ok(Math.abs(v.scrollLeft - (400 * Math.exp(.2) - 100)) < 1e-9); assert.ok(Math.abs(v.scrollTop - (300 * Math.exp(.2) - 100)) < 1e-9);
  assert.equal(emit(v, 'wheel', { metaKey: true, deltaY: 100, clientX: 111, clientY: 121 }).prevented, true);
  assert.equal(zoomText(h), '100%'); assert.ok(Math.abs(v.scrollLeft - 300) < 1e-9); assert.ok(Math.abs(v.scrollTop - 200) < 1e-9); assert.deepEqual(h.calls, []);
});
test('hidden Fit is inert, narrow Fit explains its limit, and destroy makes retained navigation inert', () => {
  const h = harness(); h.viewport.clientWidth = 0; emit(h.action('fit-view'), 'click'); assert.equal(zoomText(h), '100%');
  h.viewport.clientWidth = 20; emit(h.action('fit-view'), 'click'); assert.match(h.byClass('graph-canvas-status').textContent, /窗口过窄/);
  const zoom = h.action('zoom-in'), v = h.viewport; h.handle.destroy(); emit(zoom, 'click'); emit(v, 'pointerdown');
  assert.equal(h.container.children.length, 0); assert.equal(v.captured.size, 0); assert.deepEqual(h.calls, []);
});

test('small trackpad deltas are proportional, line/page units are bounded and invalid deltas are inert', () => {
  const h = harness(), v = h.viewport;
  for (let i = 0; i < 20; i++) emit(v, 'wheel', { ctrlKey: true, deltaY: -1 });
  assert.equal(zoomText(h), '104%');
  const before = zoomText(h); assert.equal(emit(v, 'wheel', { ctrlKey: true, deltaY: NaN }).prevented, false); assert.equal(zoomText(h), before);
  for (const mode of [1, 2]) { const n = harness(); emit(n.viewport, 'wheel', { ctrlKey: true, deltaY: -1, deltaMode: mode }); assert.ok(parseInt(zoomText(n)) > 100 && parseInt(zoomText(n)) < 200); }
  assert.deepEqual(h.calls, []);
});
test('zoom ends active pan capture and stale pointer events cannot undo the new camera', () => {
  const h = harness(), v = h.viewport; v.scrollLeft = 300; v.scrollTop = 200;
  emit(v, 'pointerdown'); emit(v, 'pointermove', { clientX: 50, clientY: 80 }); emit(h.action('zoom-in'), 'click');
  const after = { x: v.scrollLeft, y: v.scrollTop, zoom: zoomText(h) }; assert.equal(v.captured.size, 0);
  emit(v, 'pointermove', { clientX: 0, clientY: 0 }); emit(v, 'pointerup');
  assert.deepEqual({ x: v.scrollLeft, y: v.scrollTop, zoom: zoomText(h) }, after); assert.deepEqual(h.calls, []);
});
