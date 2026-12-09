import assert from 'node:assert/strict';
import test from 'node:test';
import { LIMITS } from '../contracts.ts';
import { readRequestBody, validateRequest } from '../http_guard.ts';
import { apiError } from './test-helpers.mjs';

// These are in-memory request records, not listening HTTP servers or sockets.
const authority = Object.freeze({
  host: '127.0.0.1:43127', origin: 'http://127.0.0.1:43127', token: 'ab'.repeat(32),
});
function request(overrides = {}) {
  return {
    method: 'GET', url: '/api/bootstrap',
    ...overrides,
    headers: { host: authority.host, 'x-bugu-token': authority.token, ...overrides.headers },
  };
}
function body(chunks, headers = {}) {
  return {
    headers: { 'content-type': 'application/json', ...headers },
    async *[Symbol.asyncIterator]() {
      for (const chunk of chunks) yield Buffer.isBuffer(chunk) ? chunk : Buffer.from(chunk);
    },
  };
}

test('exact loopback authority accepts GET and origin-bound POST', () => {
  assert.deepEqual(validateRequest(request(), authority), { url: '/api/bootstrap', api: true });
  assert.deepEqual(validateRequest(request({ method: 'POST', url: '/api/sessions', headers: { origin: authority.origin } }), authority), { url: '/api/sessions', api: true });
  assert.deepEqual(validateRequest(request({ url: '/', headers: { 'x-bugu-token': undefined } }), authority), { url: '/', api: false });
});

test('Host is exact and cannot be replaced by proxy or alternate loopback names', () => {
  for (const host of [undefined, 'localhost:43127', '127.0.0.1', '127.0.0.1:43128', '[::1]:43127', 'example.test', `${authority.host},example.test`, [authority.host]]) {
    assert.throws(() => validateRequest(request({ headers: { host, 'x-forwarded-host': authority.host } }), authority), apiError('invalid_host', 403));
  }
});

test('Origin must match scheme, host and port exactly when supplied', () => {
  for (const origin of ['null', 'http://localhost:43127', 'https://127.0.0.1:43127', 'http://127.0.0.1:43128', `${authority.origin}/`, 'https://attacker.invalid', [authority.origin]]) {
    assert.throws(() => validateRequest(request({ headers: { origin } }), authority), apiError('invalid_origin', 403));
  }
});

test('mutating API calls require Origin even with a correct token', () => {
  assert.throws(() => validateRequest(request({ method: 'POST', url: '/api/sessions' }), authority), apiError('invalid_origin', 403));
  assert.deepEqual(validateRequest(request({ method: 'POST', headers: { origin: authority.origin } }), authority), { url: '/api/bootstrap', api: true });
});

test('API token rejects absence, wrong value, arrays and multibyte input safely', () => {
  for (const token of [undefined, '', 'a', 'cd'.repeat(32), `${authority.token}0`, [authority.token], 'é'.repeat(64), 'é'.repeat(32)]) {
    assert.throws(() => validateRequest(request({ headers: { 'x-bugu-token': token } }), authority), apiError('unauthorized', 401));
  }
});

test('Fetch Metadata rejects same-site and cross-site access, even with the token', () => {
  for (const site of ['same-origin', 'none']) {
    assert.equal(validateRequest(request({ headers: { 'sec-fetch-site': site } }), authority).api, true);
  }
  for (const site of ['same-site', 'cross-site', 'unknown', ['same-origin']]) {
    assert.throws(() => validateRequest(request({ headers: { 'sec-fetch-site': site } }), authority), apiError('invalid_origin', 403));
  }
});

test('duplicate critical raw headers fail before normalized values are trusted', () => {
  for (const header of ['host', 'origin', 'x-bugu-token', 'content-length', 'content-type']) {
    const req = request({ rawHeaders: [header, 'first', header.toUpperCase(), 'second'] });
    assert.throws(() => validateRequest(req, authority), apiError('duplicate_header', 400));
  }
  assert.equal(validateRequest(request({ rawHeaders: ['Host', authority.host, 'X-Bugu-Token', authority.token] }), authority).api, true);
});

test('unsupported methods do not pass the authority gate', () => {
  for (const method of ['PUT', 'PATCH', 'DELETE', 'OPTIONS', 'HEAD', 'TRACE', 'CONNECT', undefined]) {
    assert.throws(() => validateRequest(request({ method }), authority), apiError('method_not_allowed', 405));
  }
});

test('request routes reject absolute targets, queries, fragments and encoded separators', () => {
  for (const url of ['', undefined, 'http://127.0.0.1:43127/api/bootstrap', 'api/bootstrap', '/api/bootstrap?token=leak', '/api/bootstrap#token=leak', '/api/%62ootstrap', '/api/%2e%2e/secret', '/api\\bootstrap']) {
    assert.throws(() => validateRequest(request({ url }), authority), apiError('invalid_route', 400));
  }
});

test('JSON request body accepts split chunks and the exact byte limit', async () => {
  assert.deepEqual(await readRequestBody(body(['{"request', 'Id":"r1"}'])), { requestId: 'r1' });
  const payload = JSON.stringify({ value: 'x'.repeat(LIMITS.bodyBytes - Buffer.byteLength('{"value":""}')) });
  assert.equal(Buffer.byteLength(payload), LIMITS.bodyBytes);
  const parsed = await readRequestBody(body([payload.slice(0, 100), payload.slice(100)], { 'content-length': String(LIMITS.bodyBytes) }));
  assert.equal(parsed.value.length, LIMITS.bodyBytes - Buffer.byteLength('{"value":""}'));
});

test('JSON request body requires exact content type and no content encoding', async () => {
  for (const type of [undefined, '', 'text/plain', 'application/json; charset=utf-8', ['application/json']]) {
    await assert.rejects(readRequestBody(body(['{}'], { 'content-type': type })), apiError('content_type', 415));
  }
  for (const encoding of ['gzip', 'br', 'identity']) {
    await assert.rejects(readRequestBody(body(['{}'], { 'content-encoding': encoding })), apiError('content_encoding', 415));
  }
});

test('oversized and malformed declared body lengths fail before consuming chunks', async () => {
  for (const length of [String(LIMITS.bodyBytes + 1), '-1', '1.5', '1e3', ' 2', '2,2', 'Infinity']) {
    let consumed = false;
    const req = {
      headers: { 'content-type': 'application/json', 'content-length': length },
      async *[Symbol.asyncIterator]() { consumed = true; yield Buffer.from('{}'); },
    };
    await assert.rejects(readRequestBody(req), apiError('body_limit', 413));
    assert.equal(consumed, false);
  }
});

test('streamed byte limit applies with absent or understated Content-Length', async () => {
  const chunks = [Buffer.alloc(LIMITS.bodyBytes, 0x20), Buffer.from('{}')];
  await assert.rejects(readRequestBody(body(chunks)), apiError('body_limit', 413));
  await assert.rejects(readRequestBody(body(chunks, { 'content-length': '2' })), apiError('body_limit', 413));
});

test('malformed JSON is distinguished from non-object JSON', async () => {
  for (const value of ['', '{', '{"requestId":}', '{} trailing']) {
    await assert.rejects(readRequestBody(body([value])), apiError('invalid_json', 400));
  }
  for (const value of ['null', '[]', '"text"', 'true', '123']) {
    await assert.rejects(readRequestBody(body([value])), apiError('invalid_request', 400));
  }
});

test('UTF-8 body limits count bytes rather than JavaScript string characters', async () => {
  const payload = JSON.stringify({ value: 'é'.repeat(LIMITS.bodyBytes / 2) });
  assert.ok(payload.length < LIMITS.bodyBytes);
  assert.ok(Buffer.byteLength(payload) > LIMITS.bodyBytes);
  await assert.rejects(readRequestBody(body([payload])), apiError('body_limit', 413));
});
