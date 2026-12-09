// Production canvas, pure geometry and DOM event dispatch. Not real browser/native evidence.
import test from 'node:test';
import {constantTempoFacts} from '../constant_tempo.ts';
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

test('constant canvas arrangement opt-in opens real controls, legacy remains inert, and loss cancels a drag',async()=>{
 for(const enabled of [false,true]){
  const h=harness(),draft={...h.model.draft,constant_tempo:constantTempoFacts(125),constant_tempo_edit:enabled?{schema:'bugu.sme.constant-tempo-edit/v1'}:undefined};
  h.update({draft,structureEditable:enabled});
  const node=h.node('a');emit(node,'keydown',{key:'ArrowRight'});await settle();
  assert.equal(mutations(h).length,enabled?1:0);assert.equal(h.action('connect-mode').hidden,!enabled);
  h.calls.length=0;emit(h.action('zoom-out'),'click');assert.equal(mutations(h).length,0);
 }
 for(const change of ['capability','revision','cancel']){
  const h=harness();h.update({draft:{...h.model.draft,constant_tempo:constantTempoFacts(125)},structureEditable:true});const node=h.node('a');
  emit(node,'pointerdown');emit(node,'pointermove',{clientX:170});
  if(change==='capability')h.update({structureEditable:false});else if(change==='revision')h.update({contextKey:'new-session:1'});else emit(node,'keydown',{key:'Escape'});
  emit(node,'pointerup');await settle();assert.equal(mutations(h).length,0,change);
 }
});
