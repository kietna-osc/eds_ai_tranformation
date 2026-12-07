/* apimAuth.js: the check of APIM's managed-identity token that replaces the function key.
   Tokens are signed with a key pair made here; the "tenant's signing keys" are its public JWK. */
const test = require('node:test');
const assert = require('node:assert');
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { createVerifier, guard, enabled } = require('../src/apimAuth');

const TENANT = 'd4e484ed-0018-471f-b7c2-3265f48203f3';
const AUDIENCE = 'api://652e20e5-6a5a-46c6-a42a-67076fcce01e';
const APIM = 'ce981370-d2c5-4111-a3b4-572c1b9b88db';
const CLIENT = '53ddbbff-90ae-4085-858e-9923b3c6a3d9';   // a caller's own app: same audience, not APIM
const NOW = Date.UTC(2026, 11, 3, 3, 0, 0);
const nowS = NOW / 1000;

const pair = () => crypto.generateKeyPairSync('rsa', { modulusLength: 2048 });
const signer = pair();
const other = pair();
const jwk = (kp, kid) => ({ ...kp.publicKey.export({ format: 'jwk' }), kid, kty: 'RSA', use: 'sig' });
const b64 = (o) => Buffer.from(JSON.stringify(o)).toString('base64url');

function token(claims = {}, { kid = 'k1', key = signer.privateKey, alg = 'RS256' } = {}) {
  const head = b64({ alg, kid, typ: 'JWT' });
  const body = b64({
    aud: AUDIENCE, iss: `https://sts.windows.net/${TENANT}/`, tid: TENANT, appid: APIM,
    iat: nowS - 60, nbf: nowS - 60, exp: nowS + 3600, ...claims,
  });
  const sig = crypto.sign('RSA-SHA256', Buffer.from(`${head}.${body}`), key).toString('base64url');
  return `Bearer ${head}.${body}.${sig}`;
}

function verifier(opts = {}) {
  const fetches = { count: 0 };
  const v = createVerifier({
    tenant: TENANT, audience: AUDIENCE, appId: APIM, now: () => NOW,
    fetchKeys: async () => { fetches.count += 1; return { keys: [jwk(signer, 'k1')] }; },
    ...opts,
  });
  return { v, fetches };
}

test('APIM managed-identity token (v1) passes', async () => {
  const { v } = verifier();
  const r = await v(token());
  assert.strictEqual(r.ok, true);
  assert.strictEqual(r.claims.appid, APIM);
});

test('v2 token (azp, bare audience, v2 issuer) passes', async () => {
  const { v } = verifier();
  const r = await v(token({ appid: undefined, azp: APIM, aud: AUDIENCE.slice(6), iss: `https://login.microsoftonline.com/${TENANT}/v2.0` }));
  assert.strictEqual(r.ok, true);
});

test('refused: no token, not a bearer token, malformed', async () => {
  const { v } = verifier();
  for (const h of [undefined, '', 'Basic abc', 'Bearer abc', 'Bearer a.b.c']) {
    const r = await v(h);
    assert.strictEqual(r.ok, false, String(h));
    assert.strictEqual(r.status, 401);
  }
});

test("refused: a caller's own token for the same audience (not APIM)", async () => {
  const { v } = verifier();
  const r = await v(token({ appid: CLIENT }));
  assert.deepStrictEqual([r.ok, r.reason], [false, 'caller is not APIM']);
});

test('refused: wrong audience, tenant, issuer', async () => {
  const { v } = verifier();
  assert.strictEqual((await v(token({ aud: 'https://management.azure.com' }))).reason, 'wrong audience');
  assert.strictEqual((await v(token({ tid: '00000000-0000-0000-0000-000000000000' }))).reason, 'wrong tenant');
  assert.strictEqual((await v(token({ iss: 'https://sts.windows.net/00000000-0000-0000-0000-000000000000/' }))).reason, 'wrong issuer');
});

test('refused: expired, not yet valid; 5 minutes of clock skew allowed', async () => {
  const { v } = verifier();
  assert.strictEqual((await v(token({ exp: nowS - 301 }))).reason, 'token expired');
  assert.strictEqual((await v(token({ exp: nowS - 299 }))).ok, true);
  assert.strictEqual((await v(token({ nbf: nowS + 301 }))).reason, 'token not yet valid');
  assert.strictEqual((await v(token({ exp: undefined }))).reason, 'token expired');
});

test('refused: tampered claims, wrong key, unsupported algorithm', async () => {
  const { v } = verifier();
  const [head, , sig] = token().slice(7).split('.');
  const forged = b64({ aud: AUDIENCE, iss: `https://sts.windows.net/${TENANT}/`, tid: TENANT, appid: APIM, exp: nowS + 99999 });
  assert.strictEqual((await v(`Bearer ${head}.${forged}.${sig}`)).reason, 'bad signature');
  assert.strictEqual((await v(token({}, { key: other.privateKey }))).reason, 'bad signature');
  assert.match((await v(token({}, { alg: 'HS256' }))).reason, /unsupported token/);
});

test('signing keys: cached, re-read on an unknown kid at most every 5 minutes', async () => {
  let now = NOW;
  const { v, fetches } = verifier({ now: () => now });
  await v(token());
  await v(token());
  assert.strictEqual(fetches.count, 1);
  assert.strictEqual((await v(token({}, { kid: 'k2' }))).reason, 'unknown signing key');
  assert.strictEqual(fetches.count, 1, 'keys are only 0 s old');
  now += 6 * 60 * 1000;
  await v(token({}, { kid: 'k2' }));
  assert.strictEqual(fetches.count, 2);
});

test('signing keys: 503 when they cannot be read; old keys kept when a refresh fails', async () => {
  const down = createVerifier({ tenant: TENANT, audience: AUDIENCE, appId: APIM, now: () => NOW, fetchKeys: async () => { throw new Error('offline'); } });
  const r = await down(token());
  assert.deepStrictEqual([r.ok, r.status], [false, 503]);

  let now = NOW;
  let fail = false;
  const v = createVerifier({
    tenant: TENANT, audience: AUDIENCE, appId: APIM, now: () => now,
    fetchKeys: async () => { if (fail) throw new Error('offline'); return { keys: [jwk(signer, 'k1')] }; },
  });
  assert.strictEqual((await v(token())).ok, true);
  fail = true;
  now += 25 * 3600 * 1000;   // past the daily refresh
  assert.strictEqual((await v(token({ exp: now / 1000 + 600, nbf: now / 1000 - 60 }))).ok, true);
});

test('not configured: every request refused (fails closed)', async () => {
  const v = createVerifier({ tenant: TENANT, audience: '', appId: APIM, fetchKeys: async () => ({ keys: [] }) });
  const r = await v(token());
  assert.deepStrictEqual([r.ok, r.status], [false, 500]);
});

test('guard: runs the handler only with a valid token', async () => {
  const { v } = verifier();
  let ran = 0;
  const h = guard(async () => { ran += 1; return { status: 200 }; }, v);
  const ctx = { functionName: 'historyList', warn() {}, error() {} };
  const req = (auth) => ({ headers: new Map(auth ? [['authorization', auth]] : []) });
  assert.strictEqual((await h(req(token()), ctx)).status, 200);
  const refused = await h(req(token({ appid: CLIENT })), ctx);
  assert.deepStrictEqual([refused.status, refused.jsonBody], [401, { error: 'Unauthorized' }]);
  assert.strictEqual((await h(req(), ctx)).status, 401);
  assert.strictEqual(ran, 1);
});

test('enabled(): by FUNC_AUTH_LEVEL=anonymous or APIM_TOKEN_APP_ID', () => {
  const keep = { ...process.env };
  try {
    delete process.env.FUNC_AUTH_LEVEL; delete process.env.APIM_TOKEN_APP_ID;
    assert.strictEqual(enabled(), false);
    process.env.FUNC_AUTH_LEVEL = 'anonymous';
    assert.strictEqual(enabled(), true);
    delete process.env.FUNC_AUTH_LEVEL; process.env.APIM_TOKEN_APP_ID = APIM;
    assert.strictEqual(enabled(), true);
  } finally {
    process.env = keep;
  }
});

/* index.js wiring, in a child process (own environment and module cache): auth level per
   route, and whether route() put the check in front of the handlers (health never). */
function loadIndex(env) {
  const script = `
    const Module = require('node:module');
    const path = require('node:path');
    const src = (f) => path.resolve(${JSON.stringify(path.resolve(__dirname, '../src'))}, f);
    const routes = {};
    const fakes = {
      '@azure/functions': { app: { http: (n, o) => { routes[n] = o; } } },
      [src('db.js')]: { exec: async () => [], sql: new Proxy(() => 't', { get: () => () => 't' }), isRetryable: () => false },
      [src('blobImages.js')]: new Proxy({ enabled: () => false }, { get: (t, k) => t[k] || (() => null) }),
    };
    const orig = Module._load;
    Module._load = function (r, p, ...rest) {
      if (fakes[r]) return fakes[r];
      if (p && r.startsWith('.')) { const f = Module._resolveFilename(r, p); if (fakes[f]) return fakes[f]; }
      return orig.call(this, r, p, ...rest);
    };
    require(src('index.js'));
    (async () => {
      // No token: a checked route refuses (401, or 500 when unconfigured); an unchecked one runs.
      const ctx = (n) => ({ functionName: n, log() {}, warn() {}, error() {} });
      const req = { headers: new Map(), query: new URLSearchParams(), params: {} };
      const status = {};
      for (const name of ['historyList', 'health']) status[name] = (await routes[name].handler(req, ctx(name))).status;
      const levels = [...new Set(Object.entries(routes).filter(([n]) => n !== 'health').map(([, o]) => o.authLevel))];
      console.log(JSON.stringify({ levels, health: routes.health.authLevel, routes: Object.keys(routes).length, status }));
    })();`;
  const clean = { ...process.env };
  delete clean.FUNC_AUTH_LEVEL; delete clean.APIM_TOKEN_APP_ID; delete clean.APIM_TOKEN_TENANT; delete clean.APIM_TOKEN_AUDIENCE;
  return JSON.parse(execFileSync(process.execPath, ['-e', script], { env: { ...clean, ...env }, encoding: 'utf8' }).trim().split('\n').pop());
}

test('index.js: default = function key, no token check', () => {
  const r = loadIndex({});
  // Every route() in index.js except imageUpload, which registers only with Blob Storage configured (faked off here)
  const declared = (fs.readFileSync(path.resolve(__dirname, '../src/index.js'), 'utf8').match(/^\s*route\('/gm) || []).length;
  assert.deepStrictEqual([r.levels, r.health, r.routes], [['function'], 'anonymous', declared - 1]);
  assert.deepStrictEqual(r.status, { historyList: 200, health: 200 });
});

test('index.js: in between = function key AND token check', () => {
  const r = loadIndex({ APIM_TOKEN_APP_ID: APIM, APIM_TOKEN_TENANT: TENANT, APIM_TOKEN_AUDIENCE: AUDIENCE });
  assert.deepStrictEqual([r.levels, r.status], [['function'], { historyList: 401, health: 200 }]);
});

test('index.js: no key = anonymous routes behind the token check; unconfigured fails closed', () => {
  const r = loadIndex({ FUNC_AUTH_LEVEL: 'anonymous', APIM_TOKEN_APP_ID: APIM, APIM_TOKEN_TENANT: TENANT, APIM_TOKEN_AUDIENCE: AUDIENCE });
  assert.deepStrictEqual([r.levels, r.status], [['anonymous'], { historyList: 401, health: 200 }]);
  const bare = loadIndex({ FUNC_AUTH_LEVEL: 'anonymous' });
  assert.deepStrictEqual([bare.levels, bare.status], [['anonymous'], { historyList: 500, health: 200 }]);
});
