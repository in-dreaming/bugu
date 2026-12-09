import {authoredTimingInput,validateAuthoredTimingEdit} from '../authored_timing.ts';
// Real HTTP-backed production app + preparation controller DOM harness. NOT a browser.
import assert from 'node:assert/strict';
import vm from 'node:vm';
import {readFile} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';
import {webcrypto} from 'node:crypto';
import path from 'node:path';
import {fileURLToPath,pathToFileURL} from 'node:url';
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
  click() { this.emit('click'); }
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

export async function makeUI(owner, {editorRoot=path.resolve(path.dirname(fileURLToPath(import.meta.url)),'..'),compiled=false}={}) {
 const webRoot=path.join(editorRoot,'web'),extension=compiled?'js':'ts';
 const {sameConstantTempo}=await import(pathToFileURL(path.join(editorRoot,compiled?'web/constant_tempo.js':'constant_tempo.ts')).href);
 const {LivePlayer}=await import(pathToFileURL(path.join(webRoot,'live.'+extension)).href);
 const {canResubmitPending}=await import(pathToFileURL(path.join(webRoot,'recovery.'+extension)).href);
 const html=await readFile(path.join(webRoot,'index.html'),'utf8');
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

 const find=id=>{if(elements.has(id))return elements.get(id);for(const e of elements.values()){const f=e.querySelectorAll('button,select,option,input,p,div,ol,li,label,span,section,h2,h3,h4,strong,form').find(x=>x.id===id);if(f)return f;}throw Error('Missing element '+id);};
 const values=new Map(),requests=[],windowEvents=new Element();
 const strip=s=>stripTypeScriptTypes(s,{mode:'strip'}).replace(/^import .*;\s*$/gm,'').replace(/^export /gm,'');
 const source=(await Promise.all(['route_audition','wav_preparation','authored_timing_table','app'].map(async n=>strip(await readFile(path.join(webRoot,n+'.'+extension),'utf8'))))).join('\n').replace('void initialize();',`globalThis.app={initialize,setSession,render,showStemCreation,createFromStems,showMedia,submitMedia,capturePreparedHandoff,refreshRecovery,getSession:()=>session,getPending:()=>pending,getTray:()=>stemTray,getPrep:()=>wavPreparation};`);
 const env=vm.createContext({authoredTimingInput,validateAuthoredTimingEdit,mountMediaCatalog:()=>({update(){},destroy(){},stopPlayback(){}}),mountSourceWaveform:()=>({update(){},destroy(){}}),mountGraphCanvas:()=>({update(){},destroy(){}}),sameConstantTempo,LivePlayer,canResubmitPending,Event,console,URLSearchParams,URL,Blob,File,Response,AbortController,TextEncoder,TextDecoder,crypto:webcrypto,setTimeout,
 document:{getElementById:id=>find(id),createElement:tag=>new Element(tag),createTextNode:text=>Object.assign(new Element(),{textContent:text}),addEventListener(){}},Option,
 window:{location:{hash:'#token='+owner.token,pathname:'/',search:''},addEventListener:(...a)=>windowEvents.addEventListener(...a),setTimeout},history:{state:null,replaceState(){}},
 sessionStorage:{getItem:k=>values.get(k)??null,setItem:(k,v)=>values.set(k,v),removeItem:k=>values.delete(k)},
 fetch:async(url,options={})=>{requests.push({url,method:options.method||'GET'});return fetch(owner.origin+url,{...options,headers:{...options.headers,...(options.method==='POST'?{Origin:owner.origin}:{})}});}});
 vm.runInContext(source,env);await env.app.initialize();
 return {app:env.app,requests,values,element:find,click:id=>find(id).emit('click'),input(id,value){find(id).value=value;find(id).emit('input');},change(id,value){find(id).value=value;find(id).emit('change');},file(id,file){find(id).files=[file];find(id).emit('change');}};
}
