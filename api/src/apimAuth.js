/* Checks the Entra ID token that APIM adds with its managed identity
   (policy <authentication-managed-identity>), so the Function App needs no function key.

   App Service Authentication (Easy Auth) could do this in front of the app. The app checks the
   token itself instead: the same on every hosting plan (Easy Auth support on Flex Consumption is
   unclear) and covered by tests. Every route except GET /api/health goes through guard()
   (wrapped around each handler by route() in index.js).

   App settings (set by deploy/lib/api.ps1 from FunctionApp.TokenAuth):
     APIM_TOKEN_TENANT    tenant ID
     APIM_TOKEN_AUDIENCE  audience APIM asks for, e.g. api://652e20e5-... (EDS-Package-API)
     APIM_TOKEN_APP_ID    client ID of APIM's managed identity: the only caller let in
   A token passes when its RS256 signature matches one of the tenant's published signing
   keys and its tenant, issuer, audience, caller (appid / azp) and lifetime are right.
   Callers' own tokens for the same audience (EDS-Package-Client) are refused: wrong appid.
   If the check is switched on but not configured, every request is refused (fails closed). */
const crypto = require('node:crypto');

const CLOCK_SKEW_SECONDS = 300;
const KEYS_MAX_AGE_MS = 24 * 3600 * 1000;    // signing keys are re-read once a day
const KEYS_REFRESH_MIN_MS = 5 * 60 * 1000;   // and at most every 5 minutes on an unknown kid

/** True when the check must run: routes need no key, or the token settings are present. */
const enabled = () => process.env.FUNC_AUTH_LEVEL === 'anonymous' || Boolean(process.env.APIM_TOKEN_APP_ID);

const decodePart = (s) => JSON.parse(Buffer.from(s, 'base64url').toString('utf8'));

/** Reads the tenant's signing keys (v2 and v1 endpoints; tokens of either version). */
async function fetchTenantKeys(tenant) {
  const keys = [];
  for (const url of [
    `https://login.microsoftonline.com/${tenant}/discovery/v2.0/keys`,
    `https://login.microsoftonline.com/${tenant}/discovery/keys`,
  ]) {
    const r = await fetch(url);
    if (!r.ok) throw new Error(`${url} returned ${r.status}`);
    keys.push(...(await r.json()).keys);
  }
  return { keys };
}

/** verify(authorizationHeader) -> { ok: true, claims } | { ok: false, status, reason }.
 *  fetchKeys() returns a JWKS ({ keys: [...] }); now() returns milliseconds. */
function createVerifier({ tenant, audience, appId, fetchKeys = () => fetchTenantKeys(tenant), now = () => Date.now() }) {
  let keys = null;
  let fetchedAt = 0;
  let pending = null;

  const load = async (unknownKid) => {
    const age = now() - fetchedAt;
    if (keys && age < (unknownKid ? KEYS_REFRESH_MIN_MS : KEYS_MAX_AGE_MS)) return keys;
    if (!pending) {
      pending = (async () => {
        try {
          const jwks = await fetchKeys();
          const map = new Map();
          for (const k of jwks.keys || []) {
            if (k.kty === 'RSA' && k.kid && !map.has(k.kid)) map.set(k.kid, crypto.createPublicKey({ key: k, format: 'jwk' }));
          }
          keys = map;
          fetchedAt = now();
        } catch (e) {
          if (!keys) throw e;   // keep the keys we have when a refresh fails
        } finally {
          pending = null;
        }
        return keys;
      })();
    }
    return pending;
  };

  const issuers = [`https://sts.windows.net/${tenant}/`, `https://login.microsoftonline.com/${tenant}/v2.0`];
  const audiences = [audience, String(audience).replace(/^api:\/\//, '')];
  const fail = (reason, status = 401) => ({ ok: false, status, reason });

  return async function verify(authorization) {
    if (!tenant || !audience || !appId) return fail('token check is not configured (APIM_TOKEN_* settings)', 500);
    const m = /^Bearer\s+([\w-]+)\.([\w-]+)\.([\w-]+)$/.exec(authorization || '');
    if (!m) return fail('no bearer token');
    let header;
    let claims;
    try {
      header = decodePart(m[1]);
      claims = decodePart(m[2]);
    } catch {
      return fail('malformed token');
    }
    if (header.alg !== 'RS256' || !header.kid) return fail(`unsupported token (alg ${header.alg})`);

    let key;
    try {
      key = (await load(false)).get(header.kid) || (await load(true)).get(header.kid);
    } catch (e) {
      return fail(`signing keys unavailable: ${e.message}`, 503);
    }
    if (!key) return fail('unknown signing key');
    const signed = Buffer.from(`${m[1]}.${m[2]}`);
    if (!crypto.verify('RSA-SHA256', signed, key, Buffer.from(m[3], 'base64url'))) return fail('bad signature');

    const t = Math.floor(now() / 1000);
    if (claims.tid !== tenant) return fail('wrong tenant');
    if (!issuers.includes(claims.iss)) return fail('wrong issuer');
    if (!audiences.includes(claims.aud)) return fail('wrong audience');
    if ((claims.appid || claims.azp) !== appId) return fail('caller is not APIM');
    if (typeof claims.exp !== 'number' || claims.exp + CLOCK_SKEW_SECONDS < t) return fail('token expired');
    if (typeof claims.nbf === 'number' && claims.nbf - CLOCK_SKEW_SECONDS > t) return fail('token not yet valid');
    return { ok: true, claims };
  };
}

let defaultVerifier = null;
const verifierFromSettings = () => defaultVerifier || (defaultVerifier = createVerifier({
  tenant: process.env.APIM_TOKEN_TENANT || '',
  audience: process.env.APIM_TOKEN_AUDIENCE || '',
  appId: process.env.APIM_TOKEN_APP_ID || '',
}));

/** Wraps an HTTP handler: it runs only for a request carrying APIM's token. */
function guard(handler, verify = verifierFromSettings()) {
  return async (request, context) => {
    const r = await verify(request.headers.get('authorization'));
    if (!r.ok) {
      (r.status >= 500 ? context.error : context.warn).call(context, `${context.functionName}: request refused, ${r.reason}`);
      return { status: r.status, jsonBody: { error: r.status === 401 ? 'Unauthorized' : 'Authentication unavailable' }, headers: { 'Cache-Control': 'no-store' } };
    }
    return handler(request, context);
  };
}

module.exports = { enabled, createVerifier, guard, fetchTenantKeys };
