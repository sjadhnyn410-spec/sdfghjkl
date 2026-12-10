// =============================================================================
//  worker.test.mjs — exercised with `node --test worker/test/`
//
//  No dependencies. Supabase is stubbed at the fetch boundary so these tests
//  validate the Worker's own logic: routing, the device gate, response shaping,
//  token verification, and admin auth. They are deliberately *contract* tests —
//  if the shaped catalog ever starts leaking an object path, one of these fails.
// =============================================================================
import { test, beforeEach, after } from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import worker from '../worker.js';

const ENV = {
  SUPABASE_URL: 'https://project.supabase.co',
  SUPABASE_SERVICE_ROLE_KEY: 'service-role-key-for-tests',
  ENCRYPTION_KEY: 'MDEyMzQ1Njc4OWFiY2RlZjAxMjM0NTY3ODlhYmNkZWY=', // 32 bytes b64
  MANIFEST_HMAC_KEY: 'hmac-key-for-tests-0123456789abcdef',
  ADMIN_API_KEY: 'admin-key-for-tests-0123456789',
  INVITE_CODE: 'invite-code-for-tests',
  PUBLIC_HOST: 'https://api.test.dev',
};

const TOKEN = 'a'.repeat(64);
const DEVICE_ID = '11111111-1111-1111-1111-111111111111';
const APP_ID = '22222222-2222-2222-2222-222222222222';
const BUILD_ID = '33333333-3333-3333-3333-333333333333';

// Mutable stub state each test can adjust.
let device;
let catalogRows;
let entitled;
let buildRow;

const realFetch = globalThis.fetch;
function setStubs() {
  device = {
    device_id: DEVICE_ID,
    udid: 'AABBCCDDEEFF00112233445566778899AABBCCDD',
    status: 'active',
    expires_at: new Date(Date.now() + 86400_000).toISOString(),
    device_name: 'iPhone اختبار',
  };
  catalogRows = [{
    app_id: APP_ID, slug: 'notes', name_ar: 'ملاحظات', name_en: 'Notes',
    subtitle_ar: 'تطبيق', subtitle_en: 'App', icon_path: 'icons/notes.png',
    accent_hex: '#4F8DFD', build_id: BUILD_ID, version: '1.4.0', build_number: 12,
    min_os: '16.0', size_bytes: 12345678, release_notes_ar: 'إصلاحات',
    release_notes_en: 'Fixes',
  }];
  entitled = true;
  buildRow = {
    id: BUILD_ID, object_path: 'payloads/notes-1.4.0.ipa',
    sha256: 'f'.repeat(64), app_id: APP_ID, version: '1.4.0',
    build_number: 12, size_bytes: 12345678,
  };
}

globalThis.fetch = async (input, init = {}) => {
  const url = typeof input === 'string' ? input : input.url;
  const method = (init.method || 'GET').toUpperCase();
  const path = new URL(url).pathname;
  const body = init.body ? JSON.parse(init.body) : null;

  const ok = (obj, status = 200) =>
    new Response(JSON.stringify(obj), { status, headers: { 'content-type': 'application/json' } });

  if (path === '/rest/v1/rpc/device_by_token') {
    return ok(device && body.p_token === TOKEN ? [device] : []);
  }
  if (path === '/rest/v1/rpc/catalog_for_device') {
    return ok(body.p_token === TOKEN && catalogRows ? catalogRows : []);
  }
  if (path.startsWith('/rest/v1/devices')) {
    if (method === 'PATCH') return ok([]);
    if (method === 'GET') return ok([device].filter(Boolean));
    return ok([]);
  }
  if (path.startsWith('/rest/v1/builds')) {
    return ok(buildRow ? [buildRow] : []);
  }
  if (path.startsWith('/rest/v1/apps')) {
    return ok([{ name_ar: 'ملاحظات', name_en: 'Notes', bundle_id: 'com.plusstore.app.notes' }]);
  }
  if (path.startsWith('/rest/v1/entitlements')) {
    return ok(entitled ? [{ app_id: APP_ID }] : []);
  }
  if (path.startsWith('/rest/v1/signing_material')) {
    return ok([]); // no material in these tests
  }
  if (path.startsWith('/rest/v1/sources')) {
    return ok([]);
  }
  if (path.startsWith('/rest/v1/audit_log')) {
    return ok([]);
  }
  if (path.startsWith('/storage/v1/object/sign/')) {
    return ok({ signedURL: '/object/sign/payloads/x.ipa?token=abc' });
  }
  return new Response('unexpected path ' + path, { status: 500 });
};

after(() => { globalThis.fetch = realFetch; });
beforeEach(setStubs);

const call = (path, { method = 'GET', token, adminKey, body } = {}) => {
  const headers = {};
  if (token) headers.authorization = `Bearer ${token}`;
  if (adminKey) headers['x-admin-key'] = adminKey;
  if (body) headers['content-type'] = 'application/json';
  return worker.fetch(
    new Request(`https://api.test.dev${path}`, {
      method, headers, body: body ? JSON.stringify(body) : undefined,
    }),
    ENV,
  );
};

// ---------------------------------------------------------------------------
test('healthz is open', async () => {
  const res = await call('/healthz');
  assert.equal(res.status, 200);
  assert.equal((await res.json()).ok, true);
});

test('catalog without a token is refused', async () => {
  const res = await call('/v1/catalog');
  assert.equal(res.status, 403);
  assert.equal((await res.json()).error, 'not_entitled');
});

test('unknown device token is refused at the gate', async () => {
  const res = await call('/v1/verify', { method: 'POST', token: 'b'.repeat(64), body: {} });
  assert.equal(res.status, 403);
  assert.equal((await res.json()).reason, 'unknown_device');
});

test('suspended device is refused and the reason is specific', async () => {
  device.status = 'suspended';
  const res = await call('/v1/verify', { method: 'POST', token: TOKEN, body: {} });
  assert.equal(res.status, 403);
  assert.equal((await res.json()).reason, 'status_suspended');
});

test('expired device is refused', async () => {
  device.expires_at = new Date(Date.now() - 1000).toISOString();
  const res = await call('/v1/verify', { method: 'POST', token: TOKEN, body: {} });
  assert.equal(res.status, 403);
  assert.equal((await res.json()).reason, 'expired');
});

test('active device passes the gate and gets a masked UDID', async () => {
  const res = await call('/v1/verify', { method: 'POST', token: TOKEN, body: {} });
  assert.equal(res.status, 200);
  const json = await res.json();
  assert.equal(json.valid, true);
  assert.equal(json.udid_masked, 'AABB…CCDD');
  assert.equal(json.signing_ready, false); // no material stubbed
});

test('shaped catalog never leaks an object path or upstream URL', async () => {
  const res = await call('/v1/catalog', { token: TOKEN });
  assert.equal(res.status, 200);
  const raw = await res.text();
  const json = JSON.parse(raw);

  assert.equal(json.apps.length, 1);
  const app = json.apps[0];
  assert.equal(app.slug, 'notes');
  assert.equal(app.build.version, '1.4.0');

  // The whole point of the edge layer: these must never appear client-side.
  assert.ok(!raw.includes('object_path'), 'object_path leaked');
  assert.ok(!raw.includes('payloads/'), 'bucket path leaked');
  assert.ok(!raw.includes('.ipa'), 'raw IPA path leaked');
  assert.ok(!raw.includes('registry_url'), 'upstream registry leaked');
  assert.ok(app.icon_url.startsWith('https://api.test.dev/v1/asset/'), 'icon must be a signed redirect');
});

test('install is refused when the device lacks the entitlement', async () => {
  entitled = false;
  const res = await call(`/v1/install/${BUILD_ID}`, { token: TOKEN });
  assert.equal(res.status, 403);
  assert.equal((await res.json()).error, 'not_entitled');
});

test('install returns a 302 to a signed URL when entitled', async () => {
  const res = await call(`/v1/install/${BUILD_ID}`, { token: TOKEN });
  assert.equal(res.status, 302);
  assert.ok(res.headers.get('location').includes('/object/sign/payloads/'));
  assert.equal(res.headers.get('cache-control'), 'no-store');
});

test('install is not a redirect loop: unknown build id 404s', async () => {
  buildRow = null;
  const res = await call('/v1/install/44444444-4444-4444-4444-444444444444', { token: TOKEN });
  assert.equal(res.status, 404);
});

test('manifest rejects a forged token', async () => {
  const res = await call(`/v1/manifest/${BUILD_ID}?t=forged.signature`);
  assert.equal(res.status, 403);
  assert.equal((await res.json()).error, 'bad_token');
});

// Mirrors issueToken() in worker.js so a *genuinely valid* token can be built
// here. Testing with `x.y` would pass for the wrong reason (bad signature rather
// than the audience check we actually want to prove).
function mintToken(payload) {
  const body = Buffer.from(JSON.stringify(payload), 'utf8').toString('base64');
  const sig = createHmac('sha256', ENV.MANIFEST_HMAC_KEY).update(body).digest('base64');
  return `${body}.${sig}`;
}

test('manifest accepts a correctly scoped, unexpired token', async () => {
  const t = mintToken({
    k: 'manifest', b: BUILD_ID, ipa: 'https://cdn.test/notes.ipa',
    exp: Math.floor(Date.now() / 1000) + 300,
  });
  const res = await call(`/v1/manifest/${BUILD_ID}?t=${encodeURIComponent(t)}`);
  assert.equal(res.status, 200);
  const plist = await res.text();
  assert.match(plist, /software-package/);
  assert.match(plist, /com\.plusstore/); // bundle id from the apps row
});

test('manifest rejects a valid token minted for a different build', async () => {
  // Correctly signed, not expired — but addressed to another build. This is the
  // audience check, and it must fail on that basis alone.
  const other = '55555555-5555-5555-5555-555555555555';
  const t = mintToken({
    k: 'manifest', b: other, ipa: 'https://cdn.test/other.ipa',
    exp: Math.floor(Date.now() / 1000) + 300,
  });
  const res = await call(`/v1/manifest/${BUILD_ID}?t=${encodeURIComponent(t)}`);
  assert.equal(res.status, 403);
  assert.equal((await res.json()).error, 'bad_token');
});

test('manifest rejects an expired token', async () => {
  const t = mintToken({
    k: 'manifest', b: BUILD_ID, ipa: 'https://cdn.test/notes.ipa',
    exp: Math.floor(Date.now() / 1000) - 5,
  });
  const res = await call(`/v1/manifest/${BUILD_ID}?t=${encodeURIComponent(t)}`);
  assert.equal(res.status, 403);
});

test('an asset token cannot be replayed against the manifest route', async () => {
  const t = mintToken({
    k: 'asset', a: APP_ID, p: 'icons/notes.png',
    exp: Math.floor(Date.now() / 1000) + 300,
  });
  const res = await call(`/v1/manifest/${BUILD_ID}?t=${encodeURIComponent(t)}`);
  assert.equal(res.status, 403);
});

test('admin routes require the key', async () => {
  const noKey = await call('/v1/admin/devices');
  assert.equal(noKey.status, 401);

  const wrongKey = await call('/v1/admin/devices', { adminKey: 'nope' });
  assert.equal(wrongKey.status, 401);

  const good = await call('/v1/admin/devices', { adminKey: ENV.ADMIN_API_KEY });
  assert.equal(good.status, 200);
});

test('enrolment rejects a bad invite code', async () => {
  const res = await call('/v1/enrol', {
    method: 'POST',
    body: { udid: 'AABBCCDDEEFF0011', invite_code: 'wrong' },
  });
  assert.equal(res.status, 403);
  assert.equal((await res.json()).error, 'bad_invite');
});

test('enrolment rejects a non-hex UDID', async () => {
  const res = await call('/v1/enrol', {
    method: 'POST',
    body: { udid: 'not-a-udid!!', invite_code: ENV.INVITE_CODE },
  });
  assert.equal(res.status, 400);
  assert.equal((await res.json()).error, 'bad_udid');
});

test('unknown routes 404 rather than falling through', async () => {
  const res = await call('/v1/nope');
  assert.equal(res.status, 404);
});
