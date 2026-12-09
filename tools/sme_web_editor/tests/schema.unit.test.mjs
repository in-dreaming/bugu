import assert from 'node:assert/strict';
import test from 'node:test';
import { parseStartupConfig } from '../config.ts';
import { parseCommand, validateDraft } from '../server.ts';
import { LIMITS } from '../contracts.ts';
import { apiError } from './test-helpers.mjs';

// Importing production parsers does not call startServer or execute an ELF.
function config() {
  return {
    workRoot: '/tmp/bugu-editor-test/work',
    executables: Object.fromEntries(['author', 'preview', 'runtime'].map(name => [name, { path: `/tmp/bugu-editor-test/tools/${name}`, sha256: 'a'.repeat(64) }])),
    projects: [{ id: 'original', name: 'Original Project', path: '/tmp/bugu-editor-test/inputs/project' }],
  };
}

function preview() {
  const raw = {
    schema: 'bugu.sme.web-draft/v1', base_project_sha256: 'a'.repeat(64),
    draft_sha256: 'b'.repeat(64), plan_sha256: 'c'.repeat(64),
    document_revision: 1, dirty: false, can_undo: false, can_redo: false,
    published: false, validation_status: 'not_run', generation: 0,
    scenes: Array.from({ length: 4 }, (_, scene) => ({
      id: `scene-${scene}`, name: `Scene ${scene}`,
      layers: Array.from({ length: 4 }, (_, layer) => ({
        id: `layer-${scene}-${layer}`, name: `Layer ${layer}`,
        sound_id: `sound-${scene}-${layer}`, sound_name: `Sound ${scene}-${layer}`,
        path: `media/sound-${scene}-${layer}.wav`, gain_db: 0,
      })),
    })),
  };
  const plan = {
    schema: 'bugu.sme.scene-edit/v1', expected_project_sha256: raw.base_project_sha256,
    actions: [{ operation: 'save', document_id: 1, expected_revision: 1, swap: null }],
  };
  return { raw, plan, planHash: raw.plan_sha256 };
}

function checkDraft(value) { return validateDraft(value.raw, value.plan, value.planHash); }

test('startup parser supplies defaults without filesystem access or mutating the input', () => {
  const input = config();
  const original = structuredClone(input);
  const parsed = parseStartupConfig(input);
  assert.deepEqual(parsed, { ...input, port: 0, recipes: [] });
  assert.deepEqual(input, original);
  assert.notEqual(parsed, input);
  assert.notEqual(parsed.executables, input.executables);
});

test('startup port is a bounded integer and never coerced', () => {
  for (const port of [0, 1, 65535]) assert.equal(parseStartupConfig({ ...config(), port }).port, port);
  for (const port of [-1, 65536, 1.5, '0', '43127', null, false, [], {}, NaN, Infinity]) {
    assert.throws(() => parseStartupConfig({ ...config(), port }), apiError('invalid_port'));
  }
});

test('startup root fields are exact and required', () => {
  for (const key of ['workRoot', 'executables', 'projects']) {
    const input = config(); delete input[key];
    assert.throws(() => parseStartupConfig(input), apiError('invalid_fields'));
  }
  for (const extra of [{ host: '0.0.0.0' }, { token: 'chosen' }, { command: 'shell' }, { allowedOrigins: ['*'] }]) {
    assert.throws(() => parseStartupConfig({ ...config(), ...extra }), apiError('invalid_fields'));
  }
});

test('all three executable pins are required with no shell or extra argv surface', () => {
  for (const role of ['author', 'preview', 'runtime']) {
    const missing = config(); delete missing.executables[role];
    assert.throws(() => parseStartupConfig(missing), apiError('invalid_fields'));
    const extra = config(); extra.executables[role].argv = ['--unsafe'];
    assert.throws(() => parseStartupConfig(extra), apiError('invalid_fields'));
    const badHash = config(); badHash.executables[role].sha256 = 'A'.repeat(64);
    assert.throws(() => parseStartupConfig(badHash), apiError('invalid_hash'));
  }
  const extraRole = config(); extraRole.executables.shell = extraRole.executables.author;
  assert.throws(() => parseStartupConfig(extraRole), apiError('invalid_fields'));
});

test('startup paths are canonical absolute literals for roots, pins and registrations', () => {
  for (const badPath of ['relative', '/', '/tmp/../escape', '/tmp//input', '/tmp/input/', '/tmp\\input', '/tmp/a\0b']) {
    const work = config(); work.workRoot = badPath;
    assert.throws(() => parseStartupConfig(work), apiError('unsafe_path'));
    const executable = config(); executable.executables.author.path = badPath;
    assert.throws(() => parseStartupConfig(executable), apiError('unsafe_path'));
    const project = config(); project.projects[0].path = badPath;
    assert.throws(() => parseStartupConfig(project), apiError('unsafe_path'));
    const recipe = config(); recipe.recipes = [{ id: 'recipe', name: 'Recipe', path: badPath }];
    assert.throws(() => parseStartupConfig(recipe), apiError('unsafe_path'));
  }
});

test('registered project and recipe lists have bounded size and exact entries', () => {
  for (const [key, limit, error] of [['projects', LIMITS.sessions, 'project_limit'], ['recipes', 8, 'recipe_limit']]) {
    const rows = Array.from({ length: limit }, (_, i) => ({ id: `id-${i}`, name: `Name ${i}`, path: `/tmp/input-${i}` }));
    assert.equal(parseStartupConfig({ ...config(), [key]: rows })[key].length, limit);
    assert.throws(() => parseStartupConfig({ ...config(), [key]: [...rows, { id: 'overflow', name: 'Overflow', path: '/tmp/overflow' }] }), apiError(error));
    for (const value of [null, {}, 'input']) assert.throws(() => parseStartupConfig({ ...config(), [key]: value }), apiError(error));
    assert.throws(() => parseStartupConfig({ ...config(), [key]: [{ ...rows[0], writable: true }] }), apiError('invalid_fields'));
    assert.throws(() => parseStartupConfig({ ...config(), [key]: [{ id: 'x', path: '/tmp/x' }] }), apiError('invalid_fields'));
  }
});

test('duplicate registration IDs and unsafe registration names fail closed', () => {
  for (const key of ['projects', 'recipes']) {
    const row = { id: 'duplicate', name: 'Name', path: '/tmp/input' };
    assert.throws(() => parseStartupConfig({ ...config(), [key]: [row, { ...row, path: '/tmp/other' }] }), apiError('duplicate_id'));
    assert.throws(() => parseStartupConfig({ ...config(), [key]: [{ ...row, id: '../escape' }] }), apiError('invalid_id'));
    assert.throws(() => parseStartupConfig({ ...config(), [key]: [{ ...row, name: ' trailing ' }] }), apiError('invalid_name'));
  }
});

test('command parser permits only exact undo, redo and fully bound swap commands', () => {
  for (const type of ['undo', 'redo']) {
    assert.deepEqual(parseCommand({ type }), { type });
    assert.throws(() => parseCommand({ type, path: '/tmp/escape' }), apiError('invalid_fields'));
  }
  const swap = { type: 'swap', layerAId: 'layer-a', layerBId: 'layer-b', expectedSoundAId: 'sound-a', expectedSoundBId: 'sound-b' };
  assert.deepEqual(parseCommand(swap), swap);
  for (const key of Object.keys(swap)) {
    const missing = { ...swap }; delete missing[key];
    assert.throws(() => parseCommand(missing), apiError('invalid_fields'));
  }
  assert.throws(() => parseCommand({ ...swap, type: 'exec' }), apiError('invalid_command'));
  assert.throws(() => parseCommand({ ...swap, sceneId: 'silently-narrow-scope' }), apiError('invalid_fields'));
});

test('authored command identities accept Unicode but enforce bytes and no controls', () => {
  const swap = { type: 'swap', layerAId: '层一', layerBId: '层二', expectedSoundAId: '声音一', expectedSoundBId: '声音二' };
  assert.deepEqual(parseCommand(swap), swap);
  assert.equal(parseCommand({ ...swap, layerAId: 'a'.repeat(255) }).layerAId.length, 255);
  for (const value of ['', 'a'.repeat(256), 'é'.repeat(128), 'line\n', 'tab\t', '\0', '\x7f', 1, null]) {
    assert.throws(() => parseCommand({ ...swap, layerAId: value }), apiError('invalid_identity'));
  }
});

test('preview validator accepts exactly the fixed-profile authority facts', () => {
  const fixture = preview();
  assert.equal(checkDraft(fixture), fixture.raw);
  fixture.raw.generation = LIMITS.generations;
  assert.equal(checkDraft(fixture).generation, LIMITS.generations);
});

test('preview cannot assert validation or publication authority', () => {
  for (const change of [{ schema: 'other/v1' }, { published: true }, { published: 'false' }, { validation_status: 'passed' }]) {
    const fixture = preview(); Object.assign(fixture.raw, change);
    assert.throws(() => checkDraft(fixture), apiError('invalid_preview', 422));
  }
});

test('preview top-level, scene and layer schemas reject missing or extra fields', () => {
  for (const select of [fixture => fixture.raw, fixture => fixture.raw.scenes[0], fixture => fixture.raw.scenes[0].layers[0]]) {
    const extra = preview(); select(extra).unsupported = 'never trust extra authority';
    assert.throws(() => checkDraft(extra), apiError('invalid_fields'));
    const missing = preview(); delete select(missing)[Object.keys(select(missing))[0]];
    assert.throws(() => checkDraft(missing), apiError('invalid_fields'));
  }
});

test('preview hashes and document revision must match the exact frozen plan', () => {
  for (const change of [{ base_project_sha256: 'd'.repeat(64) }, { plan_sha256: 'd'.repeat(64) }, { document_revision: 2 }]) {
    const fixture = preview(); Object.assign(fixture.raw, change);
    assert.throws(() => checkDraft(fixture), apiError('preview_mismatch', 422));
  }
  const malformed = preview(); malformed.raw.draft_sha256 = 'D'.repeat(64);
  assert.throws(() => checkDraft(malformed), apiError('invalid_hash'));
  const quotedRevision = preview(); quotedRevision.raw.document_revision = '1';
  assert.throws(() => checkDraft(quotedRevision), apiError('invalid_revision'));
});

test('preview state flags and generation are strictly typed and bounded', () => {
  for (const key of ['dirty', 'can_undo', 'can_redo']) {
    for (const value of [undefined, 0, 1, 'false', null]) {
      const fixture = preview(); fixture.raw[key] = value;
      assert.throws(() => checkDraft(fixture), apiError('invalid_preview', 422));
    }
  }
  for (const value of [-1, LIMITS.generations + 1, '1', 0.5, null, NaN, Infinity]) {
    const fixture = preview(); fixture.raw.generation = value;
    assert.throws(() => checkDraft(fixture), apiError('invalid_preview', 422));
  }
});

test('preview requires four scenes and four layers per scene', () => {
  for (const count of [0, 3, 5]) {
    const scenes = preview(); scenes.raw.scenes = Array.from({ length: count }, (_, i) => scenes.raw.scenes[i % 4]);
    assert.throws(() => checkDraft(scenes), apiError('invalid_preview', 422));
    const layers = preview(); layers.raw.scenes[0].layers = Array.from({ length: count }, (_, i) => layers.raw.scenes[0].layers[i % 4]);
    assert.throws(() => checkDraft(layers), apiError('invalid_preview', 422));
  }
});

test('scene, layer and sound identities cannot collide across scene boundaries', () => {
  const scenes = preview(); scenes.raw.scenes[1].id = scenes.raw.scenes[0].id;
  assert.throws(() => checkDraft(scenes), apiError('invalid_preview', 422));
  for (const key of ['id', 'sound_id']) {
    const fixture = preview(); fixture.raw.scenes[1].layers[0][key] = fixture.raw.scenes[0].layers[0][key];
    assert.throws(() => checkDraft(fixture), apiError('invalid_preview', 422));
  }
});

test('preview media paths cannot escape or disguise path components', () => {
  for (const mediaPath of ['', '/tmp/file.wav', '../file.wav', 'media/../file.wav', './file.wav', 'media//file.wav', 'media/file.wav/', 'media\\file.wav', 'media/file\0.wav', 'media/file\n.wav']) {
    const fixture = preview(); fixture.raw.scenes[0].layers[0].path = mediaPath;
    assert.throws(() => checkDraft(fixture), apiError('invalid_preview', 422));
  }
});


test('gain command preserves exact authored identity and admits bounded integer attenuation', () => {
  for (const gainDb of [-60, -12, 0]) {
    const value = { type: 'gain', layerId: 'layer-0', expectedGainDb: -3, gainDb };
    assert.deepEqual(parseCommand(value), value);
  }
});
test('gain command refuses coercion, no-op, extra fields and nonfinite old values', () => {
  const base = { type: 'gain', layerId: 'layer-0', expectedGainDb: 0, gainDb: -12 };
  for (const gainDb of [-61, 1, -1.5, '0', null, true, NaN, Infinity]) assert.throws(() => parseCommand({ ...base, gainDb }));
  for (const expectedGainDb of ['0', null, false, NaN, Infinity]) assert.throws(() => parseCommand({ ...base, expectedGainDb }));
  assert.throws(() => parseCommand({ ...base, gainDb: 0 }));
  assert.throws(() => parseCommand({ ...base, extra: true }));
});
test('preview requires genuine finite layer gains without changing source values', () => {
  const value = preview();
  value.raw.scenes[0].layers[0].gain_db = -12;
  assert.equal(checkDraft(value).scenes[0].layers[0].gain_db, -12);
  for (const gain of ['-12', null, Infinity, NaN]) {
    const changed = preview(); changed.raw.scenes[0].layers[0].gain_db = gain;
    assert.throws(() => checkDraft(changed));
  }
});
