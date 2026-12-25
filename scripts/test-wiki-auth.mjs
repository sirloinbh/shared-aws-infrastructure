// Local test of the wiki CloudFront function (wiki-auth.js.tftpl), run with: node scripts/test-wiki-auth.mjs
// It renders the template the way wiki.tf does (only ${auth_sha256} is a template variable), loads the
// function and checks the folder redirect (#174). CI does not run it: the shared CI has no test step.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';
import assert from 'node:assert/strict';

const header = 'Basic dGVzdDp0ZXN0';
const sha = createHash('sha256').update(header).digest('hex');
const source = readFileSync(new URL('../wiki-auth.js.tftpl', import.meta.url), 'utf8')
  .replace('${auth_sha256}', sha)
  .replace("import crypto from 'crypto';", '');
const handler = new Function('crypto', `${source}\nreturn handler;`)({
  createHash: (...args) => createHash(...args),
});

const call = (uri, querystring = {}, authorization = header) =>
  handler({ request: { uri, querystring, headers: authorization ? { authorization: { value: authorization } } : {} } });

// No password: 401.
assert.equal(call('/x', {}, '').statusCode, 401);
// A folder address gets index.html.
assert.equal(call('/a/').uri, '/a/index.html');
// A file passes through.
assert.equal(call('/a/b.html').uri, '/a/b.html');
// A path with no file name redirects to the folder address.
assert.equal(call('/project/term').headers.location.value, '/project/term/');
// The query string survives, with repeated keys and empty values.
assert.equal(call('/p/t', { q: { value: '1' } }).headers.location.value, '/p/t/?q=1');
assert.equal(call('/p/t', { a: { value: '1', multiValue: [{ value: '1' }, { value: '2' }] }, b: { value: '' } }).headers.location.value, '/p/t/?a=1&a=2&b');
// A leading double slash or slash-backslash must never become another host.
for (const uri of ['//evil.example/x', '///evil.example/x', '/\\evil.example/x', '/\\/evil.example/x', '/a//b/c']) {
  const location = call(uri).headers.location.value;
  assert.match(location, /^\/(?![/\\])/, `${uri} -> ${location}`);
  assert.ok(!/[/\\]{2}/.test(location), `${uri} -> ${location}`);
}
assert.equal(call('//evil.example/x').headers.location.value, '/evil.example/x/');
console.log('wiki-auth: all checks passed');
