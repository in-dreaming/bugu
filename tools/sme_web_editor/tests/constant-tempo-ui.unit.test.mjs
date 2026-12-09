import {isAuthoredTiming} from './authored-ui-test-helper.mjs';
// Source-only browser guards. No native engine, layout or audio claims.
import test from 'node:test';
import assert from 'node:assert/strict';
import vm from 'node:vm';
import { readFile } from 'node:fs/promises';
import { stripTypeScriptTypes } from 'node:module';
import { constantTempoFacts, sameConstantTempo } from '../constant_tempo.ts';
import { isFixedMeter } from '../fixed_meter.ts';
const source = await readFile(new URL('../web/app.ts', import.meta.url), 'utf8');
const html = await readFile(new URL('../web/index.html', import.meta.url), 'utf8');
function guards() {
  const fields = new Map([['stem-profile', { value: 'graph-constant-tempo-v3' }], ['stem-bpm', { value: '125' }], ['stem-project-name', { value: 'Tempo' }], ...Array.from({ length: 4 }, (_, i) => [`stem-scene-${i + 1}`, { value: `scene${i + 1}` }])]);
  const context = vm.createContext({isAuthoredTiming, element: id => fields.get(id), stemInput: id => fields.get(id), stemSlots: () => [], stemTray: [], sessionEpoch: 1, stemModalEpoch: 2, stemSelectionEpoch: 3 });
  const helpers = source.slice(source.indexOf('const STEM_TEMPO_LOOPS'), source.indexOf('type StemUploadManifest'));
  const capture = source.slice(source.indexOf('function captureStemSelection()'), source.indexOf('function clearStemCheckFeedback()'));
  const metadata = source.slice(source.indexOf('function stemMetadata()'), source.indexOf('function stemControlsBlocked()'));
  vm.runInContext(stripTypeScriptTypes(`${helpers}\n${capture}\n${metadata}`, { mode: 'strip' }), context);
  return { fields, context, run: code => vm.runInContext(code, context) };
}
test('manifest profile and schema must agree, with exact supported integer BPM', () => {
  const h = guards();
  for (const bpm of [120, 125, 128, 144, 150]) assert.equal(h.run(`validStemManifestProfile({ schema: 'bugu.sme.stem-upload/constant-tempo-v1', profile: 'graph-constant-tempo-v3', bpm: ${bpm} })`), true);
  for (const bpm of ['121', '125.5', '"125"', 'undefined']) assert.equal(h.run(`validStemManifestProfile({ schema: 'bugu.sme.stem-upload/constant-tempo-v1', profile: 'graph-constant-tempo-v3', bpm: ${bpm} })`), false);
  assert.equal(h.run(`validStemManifestProfile({ schema: 'bugu.sme.stem-upload/v1', profile: 'graph-constant-tempo-v3', bpm: 120 })`), false);
  assert.equal(h.run(`validStemManifestProfile({ schema: 'bugu.sme.stem-upload/v1', profile: 'graph-v3' })`), true);
  assert.equal(h.run(`validStemManifestProfile({ schema: 'bugu.sme.stem-upload/v1', profile: 'graph-v3', bpm: 120 })`), false);
});
test('late check/preparation ownership changes when BPM or profile changes without an event', () => {
  const h = guards(); h.run('var captured = captureStemSelection()');
  assert.equal(h.run('ownsStemSelection(captured)'), true);
  h.fields.get('stem-bpm').value = '128';
  assert.equal(h.run('ownsStemSelection(captured)'), false);
  h.fields.get('stem-bpm').value = '125';
  h.fields.get('stem-profile').value = 'graph-v3';
  assert.equal(h.run('ownsStemSelection(captured)'), false);
});
test('fixed eight-second preparation cannot enter another tempo intake', () => {
  const h = guards();
  for (const bpm of ['125', '128', '144', '150', '']) { h.fields.get('stem-bpm').value = bpm; assert.equal(h.run("preparedStemCompatible({profile:'mono48k-eight-second/v1',frames:384000})"), false); }
  h.fields.get('stem-bpm').value = '120'; assert.equal(h.run("preparedStemCompatible({profile:'mono48k-eight-second/v1',frames:384000})"), true);
  h.fields.get('stem-profile').value = 'graph-cue-v3'; assert.equal(h.run("preparedStemCompatible({profile:'mono48k-eight-second/v1',frames:384000})"), true);
  assert.match(source, /if \(derived && !preparedStemCompatible\(preparationTarget\)\) throw/);
  assert.match(source, /slots\.some\(slot => slot\.source\?\.derived && !preparedStemCompatible\(slot.source.preparationTarget\)\)/);
  assert.match(source, /stemIntake !== JSON.stringify/);
});
test('tempo option is own-source only and exposes immutable BPM', () => {
  const create = html.slice(html.indexOf('id="create-profile"'), html.indexOf('</select>', html.indexOf('id="create-profile"')));
  assert.doesNotMatch(create, /graph-constant-tempo-v3/);
  assert.match(html, /id="stem-bpm"/);
  assert.match(source, /!canArrangeGraph\(draft\) && !\['set-layer-gain', 'undo', 'redo'\]\.includes\(action.type\)/);
  assert.match(source, /const auditionSupported = Boolean\(graph && canArrangeGraph\(graph\)/);
});


test('actual canvas model preserves old/new role and capability/layout gates', () => {
  const sidechainGuards = source.slice(source.indexOf('function usesConstantSidechain('), source.indexOf('function sidechainAttachProblem('));
  const authorGuards = source.slice(source.indexOf('function isConstantTempoStinger('), source.indexOf('function isDraftAudio('));
  const modelLine = source.split('\n').find(line => line.trimStart().startsWith('const model = { draft, positions, disabled,'));
  assert.ok(modelLine, 'evaluate the actual production canvas model, not a copied layout predicate');
  const tempo = constantTempoFacts(128);
  const ordinary = {constant_tempo:tempo,constant_tempo_edit:{schema:'bugu.sme.constant-tempo-edit/v1'}};
  const stinger = {constant_tempo:tempo,stinger_overlay:{},constant_tempo_stinger_edit:{schema:'bugu.sme.constant-tempo-stinger-edit/v1'}};
  const arrangement = {...stinger,constant_tempo_stinger_arrangement:{schema:'bugu.sme.constant-tempo-stinger-arrangement/v1'}};
  const combo = {constant_tempo:tempo,stinger_overlay:{},fixed_sidechain:{},constant_tempo_stinger_sidechain_edit:{schema:'bugu.sme.constant-tempo-stinger-sidechain-edit/v1'}};
  for(const [role,base] of [['ordinary',ordinary],['old-edit',stinger],['old-arrangement',arrangement],['new-combo',combo],['new-missing-marker',{...combo,constant_tempo_stinger_sidechain_edit:undefined}]]) {
    for(const oldCap of [false,true])for(const newCap of [false,true])for(const hasLayout of [false,true]) {
      const draft={...base,...(hasLayout?{author_layout:{}}:{})};
      const context=vm.createContext({isAuthoredTiming,sameConstantTempo,isFixedMeter,draft,bootstrap:{capabilities:{constantTempoStingerEditV1:oldCap,constantTempoStingerSidechainEditV1:newCap}},positions:{},disabled:false,current:{id:'session',revision:1},canvasStateId:null,canvasEdgeId:null});
      const model=vm.runInContext(stripTypeScriptTypes(`${sidechainGuards}\n${authorGuards}\n${modelLine}\nmodel`,{mode:'strip'}),context);
      const structural=role==='ordinary'||(role==='old-arrangement'&&oldCap);
      const layout=hasLayout&&(structural||(role==='new-combo'&&newCap));
      const label=JSON.stringify({role,oldCap,newCap,hasLayout});
      assert.equal(model.structureEditable,structural,label);
      assert.equal(model.layoutEditable,layout,label);
    }
  }
});
