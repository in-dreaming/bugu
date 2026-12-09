// Pure geometry evidence only: these tests do not claim browser interaction coverage.
import test from 'node:test';
import assert from 'node:assert/strict';
import { clampGraphPoint, graphNodePositions, graphEdgeGeometry, GRAPH_CANVAS } from '../web/graph_canvas.ts';

test('canvas coordinates are finite bounded integers without mutating author metadata', () => {
  const point = { x: -13.2, y: 5000.9 };
  assert.deepEqual(clampGraphPoint(point), { x: 0, y: 4096 });
  assert.deepEqual(point, { x: -13.2, y: 5000.9 });
  assert.deepEqual(clampGraphPoint({ x: NaN, y: Infinity }), { x: 0, y: 0 });
  assert.deepEqual(clampGraphPoint({ x: 15.7, y: 32.1 }), { x: 16, y: 32 });
});

test('2–8 state defaults are deterministic and unique, including authored Unicode IDs', () => {
  for (const count of [2, 3, 5, 8]) {
    const states = Array.from({ length: count }, (_, i) => ({ id: `作者状态-${i}` }));
    const result = graphNodePositions(states);
    assert.equal(result.size, count);
    assert.equal(new Set([...result.values()].map(point => `${point.x},${point.y}`)).size, count);
    assert.deepEqual([...result], [...graphNodePositions(states)]);
    assert.deepEqual(states, Array.from({ length: count }, (_, i) => ({ id: `作者状态-${i}` })));
    for (const point of result.values()) for (const value of Object.values(point)) assert.ok(value >= 0 && value <= GRAPH_CANVAS.maxCoordinate);
  }
});

test('server positions win; missing, inherited and invalid positions use display-only defaults', () => {
  const states = [{ id: 'a' }, { id: '作者' }, { id: '__proto__' }, { id: 'constructor' }];
  const positions = JSON.parse('{"a":{"x":88,"y":91},"作者":{"x":null,"y":2},"__proto__":{"x":4000,"y":4096}}');
  const before = JSON.stringify(positions), result = graphNodePositions(states, positions);
  assert.deepEqual(result.get('a'), { x: 88, y: 91 });
  assert.deepEqual(result.get('作者'), { x: 300, y: 0 });
  assert.deepEqual(result.get('__proto__'), { x: 4000, y: 4096 });
  assert.deepEqual(result.get('constructor'), { x: 0, y: 224 });
  assert.equal(JSON.stringify(positions), before);
  assert.deepEqual(graphNodePositions([{ id: 'a' }], Object.create({ a: { x: 9, y: 9 } })).get('a'), { x: 0, y: 0 });
});

test('horizontal and vertical directed edges anchor on node borders', () => {
  const horizontal = graphEdgeGeometry({ x: 0, y: 0 }, { x: 300, y: 0 });
  assert.match(horizontal.path, /^M 264 114 C /);
  assert.match(horizontal.path, /, 348 114$/);
  assert.deepEqual(horizontal.label, { x: 306, y: 114 });
  const vertical = graphEdgeGeometry({ x: 0, y: 0 }, { x: 0, y: 224 });
  assert.match(vertical.path, /^M 156 180 C /);
  assert.match(vertical.path, /, 156 272$/);
});

test('reciprocal routes remain separately visible and all geometry is finite', () => {
  const left = { x: 0, y: 0 }, right = { x: 300, y: 0 };
  const forward = graphEdgeGeometry(left, right, true), reverse = graphEdgeGeometry(right, left, true);
  assert.notEqual(forward.path, reverse.path);
  assert.ok(forward.label.y > 114); assert.ok(reverse.label.y < 114);
  for (const [a, b, self] of [[left, right, false], [right, left, false], [left, left, false], [left, left, true], [{ x: 4096, y: 4096 }, left, false]]) {
    const geometry = graphEdgeGeometry(a, b, true, self);
    assert.doesNotMatch(geometry.path, /NaN|Infinity/);
    assert.ok(Number.isFinite(geometry.label.x) && Number.isFinite(geometry.label.y));
  }
});
