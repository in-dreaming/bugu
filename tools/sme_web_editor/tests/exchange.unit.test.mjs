import test from 'node:test';
import assert from 'node:assert/strict';
import { parseCommand, commandToPlanAction } from '../server.ts';
import { apiError } from './test-helpers.mjs';

const exchange = { type: 'exchange', layerAId: '轨道甲', layerBId: '轨道乙', expectedSegmentAId: 'segment.a', expectedSegmentBId: 'segment.b' };
test('exchange requires exact authored track and segment bindings', () => {
  assert.deepEqual(parseCommand(exchange), exchange);
  for (const key of Object.keys(exchange)) {
    const missing = { ...exchange }; delete missing[key];
    assert.throws(() => parseCommand(missing));
  }
  for (const extra of [{ gainDb: -5 }, { expectedSoundAId: 'sound' }, { sceneId: 'scene' }, { exchange: {} }]) {
    assert.throws(() => parseCommand({ ...exchange, ...extra }), apiError('invalid_fields'));
  }
  for (const key of ['layerAId', 'layerBId', 'expectedSegmentAId', 'expectedSegmentBId']) {
    for (const bad of ['', null, 1, [], 'a\n', 'a\0b', '\x7f', 'é'.repeat(128)]) {
      assert.throws(() => parseCommand({ ...exchange, [key]: bad }), apiError('invalid_identity'));
    }
    assert.equal(parseCommand({ ...exchange, [key]: 'a'.repeat(255) })[key].length, 255);
  }
});
test('exchange refuses same layer and same segment before execution', () => {
  assert.throws(() => parseCommand({ ...exchange, layerBId: exchange.layerAId }), apiError('invalid_exchange'));
  assert.throws(() => parseCommand({ ...exchange, expectedSegmentBId: exchange.expectedSegmentAId }), apiError('invalid_exchange'));
});
test('exchange plan retains membership preconditions, revision and no unrelated payload', () => {
  assert.deepEqual(commandToPlanAction(parseCommand(exchange), 7), {
    operation: 'exchange', document_id: 1, expected_revision: 7, swap: null,
    exchange: { layer_a: '轨道甲', layer_b: '轨道乙', expected_segment_a: 'segment.a', expected_segment_b: 'segment.b' },
  });
});
test('sound swap, gain and history plans remain separate from membership exchange', () => {
  assert.deepEqual(commandToPlanAction(parseCommand({ type: 'swap', layerAId: 'a', layerBId: 'b', expectedSoundAId: 'sound-a', expectedSoundBId: 'sound-b' }), 3), {
    operation: 'swap', document_id: 1, expected_revision: 3,
    swap: { layer_a: 'a', layer_b: 'b', expected_sound_a: 'sound-a', expected_sound_b: 'sound-b' },
  });
  assert.deepEqual(commandToPlanAction(parseCommand({ type: 'gain', layerId: 'a', expectedGainDb: -10, gainDb: -20 }), 4), {
    operation: 'gain', document_id: 1, expected_revision: 4, swap: null,
    gain: { layer: 'a', expected_gain_db: -10, gain_db: -20 },
  });
  for (const type of ['undo', 'redo']) assert.deepEqual(commandToPlanAction(parseCommand({ type }), 5), { operation: type, document_id: 1, expected_revision: 5, swap: null });
});
