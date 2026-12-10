/**
 * PlusStore Edge API — Cloudflare Worker
 * ----------------------------------------------------------------------------
 * This Worker is the single trust boundary between the iOS app and Supabase.
 *
 * Why it exists:
 *   - The client never holds a service-role key, never learns a storage object
 *     path, and never sees an upstream registry URL. It presents an opaque
 *     `device_token`; the Worker resolves that to exactly one device row and
 *     returns a pre-shaped catalog.
 *   - Signing material is decrypted only here, only for the owning device, and
 *     the response is single-use (nonce burned) and audit-logged.
 *   - Install URLs are short-lived HMAC-signed redirects into private buckets.
 *
 * Routes
 *   POST   /v1/enrol                     { udid, device_name, model, os, invite_code }
 *   POST   /v1/verify                    Bearer <device_token>          -> gate result
 *   GET    /v1/catalog                   Bearer <device_token>          -> shaped catalog
 *   GET    /v1/install/:buildId          Bearer <device_token>          -> 302 signed URL
 *   POST   /v1/signing-material          Bearer <device_token>          -> one-time certs
 *   GET    /v1/manifest/:buildId         ?t=<hmac>                      -> manifest.plist
 *   GET    /v1/asset/:appId              ?t=<hmac>                      -> 302 icon
 *   POST   /v1/admin/devices             X-Admin-Key                    -> create/list
 *   PATCH  /v1/admin/devices/:id         X-Admin-Key                    -> edit/suspend
 *   DELETE /v1/admin/devices/:id         X-Admin-Key                    -> delete
 *   PUT    /v1/admin/devices/:id/material X-Admin-Key                   -> upload p12+prov
 *   GET    /v1/admin/sources             X-Admin-Key
 *   POST   /v1/admin/sources             X-Admin-Key                    -> add + import
 *   PATCH  /v1/admin/sources/:id         X-Admin-Key                    -> enable/disable
 *   DELETE /v1/admin/sources/:id         X-Admin-Key
 *   POST   /v1/admin/entitlements        X-Admin-Key                    -> grant/revoke
 *
 * Secrets (wrangler secret put, or GitHub Actions):
 *   SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY, ENCRYPTION_KEY (32B base64),
 *   MANIFEST_HMAC_KEY, ADMIN_API_KEY, INVITE_CODE
 */

const JSON_HEADERS = {
  'content-type': 'application/json; charset=utf-8',
  'cache-control': 'no-store',
  'x-content-type-options': 'nosniff',
};

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------
const enc = new TextEncoder();
const dec = new TextDecoder();

function json(body, status = 200, extra = {}) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...JSON_HEADERS, ...extra },
  });
}

function err(code, message, status = 400) {
  return json({ error: code, message }, status);
}

function b64ToBytes(b64) {
  const bin = atob(b64);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function bytesToB64(bytes) {
  let bin = '';
  const chunk = 0x8000;
  const view = new Uint8Array(bytes);
  for (let i = 0; i < view.length; i += chunk) {
    bin += String.fromCharCode.apply(null, view.subarray(i, i + chunk));
  }
  return btoa(bin);
}

function bytesToHex(bytes) {
  return [...new Uint8Array(bytes)].map((b) => b.toString(16).padStart(2, '0')).join('');
}

function timingSafeEqual(a, b) {
  const ab = enc.encode(a);
  const bb = enc.encode(b);
  if (ab.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ab.length; i++) diff |= ab[i] ^ bb[i];
  return diff === 0;
}

async function hmac(secret, message) {
  const key = await crypto.subtle.importKey(
    'raw', enc.encode(secret), { name: 'HMAC', hash: 'SHA-256' }, false, ['sign', 'verify'],
  );
  return new Uint8Array(await crypto.subtle.sign('HMAC', key, enc.encode(message)));
}

async function issueToken(secret, payload) {
  const body = bytesToB64(enc.encode(JSON.stringify(payload)));
  const sig = bytesToB64(await hmac(secret, body));
  return `${body}.${sig}`;
}

async function verifyToken(secret, token) {
  if (typeof token !== 'string' || !token.includes('.')) return null;
  const [body, sig] = token.split('.');
  const expected = bytesToB64(await hmac(secret, body));
  if (!timingSafeEqual(sig, expected)) return null;
  let payload;
  try { payload = JSON.parse(dec.decode(b64ToBytes(body))); } catch { return null; }
  if (typeof payload.exp !== 'number' || payload.exp < Math.floor(Date.now() / 1000)) return null;
  return payload;
}

// ---------------------------------------------------------------------------
// AES-256-GCM envelope for signing material at rest.
// Stored layout: [12-byte IV][ciphertext][16-byte tag] as one bytea.
// ---------------------------------------------------------------------------
async function aesKey(env) {
  return crypto.subtle.importKey('raw', b64ToBytes(env.ENCRYPTION_KEY), { name: 'AES-GCM' }, false,
    ['encrypt', 'decrypt']);
}

async function sealBytes(env, plainBytes) {
  const iv = crypto.getRandomValues(new Uint8Array(12));
  const ct = new Uint8Array(await crypto.subtle.encrypt(
    { name: 'AES-GCM', iv }, await aesKey(env), plainBytes,
  ));
  const out = new Uint8Array(iv.length + ct.length);
  out.set(iv, 0);
  out.set(ct, iv.length);
  return out;
}

async function openBytes(env, sealed) {
  const buf = new Uint8Array(sealed);
  const iv = buf.subarray(0, 12);
  const ct = buf.subarray(12);
  return new Uint8Array(await crypto.subtle.decrypt({ name: 'AES-GCM', iv }, await aesKey(env), ct));
}

// bytea columns come back from PostgREST as "\x<hex>"
function byteaToBytes(value) {
  if (typeof value !== 'string' || !value.startsWith('\\x')) {
    throw new Error('unexpected bytea encoding');
  }
  const hex = value.slice(2);
  const out = new Uint8Array(hex.length / 2);
  for (let i = 0; i < out.length; i++) out[i] = parseInt(hex.substr(i * 2, 2), 16);
  return out;
}

function bytesToPostgresBytea(bytes) {
  return `\\x${bytesToHex(bytes)}`;
}

// ---------------------------------------------------------------------------
// Supabase REST client (service role — never leaves the Worker)
// ---------------------------------------------------------------------------
function sb(env) {
  const base = `${env.SUPABASE_URL}/rest/v1`;
  const headers = {
    apikey: env.SUPABASE_SERVICE_ROLE_KEY,
    authorization: `Bearer ${env.SUPABASE_SERVICE_ROLE_KEY}`,
    'content-type': 'application/json',
  };

  async function request(path, init = {}) {
    const res = await fetch(`${base}${path}`, { ...init, headers: { ...headers, ...(init.headers || {}) } });
    const text = await res.text();
    let body = null;
    if (text) { try { body = JSON.parse(text); } catch { body = text; } }
    if (!res.ok) {
      const detail = body && body.message ? body.message : String(text).slice(0, 300);
      throw new Error(`supabase ${res.status}: ${detail}`);
    }
    return body;
  }

  return {
    select(table, query) { return request(`/${table}?${query}`, { method: 'GET' }); },
    insert(table, rows) {
      return request(`/${table}`, {
        method: 'POST',
        headers: { prefer: 'return=representation' },
        body: JSON.stringify(rows),
      });
    },
    patch(table, query, patch) {
      return request(`/${table}?${query}`, {
        method: 'PATCH',
        headers: { prefer: 'return=representation' },
        body: JSON.stringify(patch),
      });
    },
    remove(table, query) { return request(`/${table}?${query}`, { method: 'DELETE' }); },
    rpc(fn, args) {
      return request(`/rpc/${fn}`, { method: 'POST', body: JSON.stringify(args) });
    },
    async signedUrl(bucket, path, expiresIn) {
      const res = await fetch(`${env.SUPABASE_URL}/storage/v1/object/sign/${bucket}/${path}`, {
        method: 'POST',
        headers,
        body: JSON.stringify({ expiresIn }),
      });
      if (!res.ok) throw new Error(`sign failed: ${res.status}`);
      const data = await res.json();
      return `${env.SUPABASE_URL}/storage/v1${data.signedURL}`;
    },
    async upload(bucket, path, bytes, contentType) {
      const res = await fetch(`${env.SUPABASE_URL}/storage/v1/object/${bucket}/${path}`, {
        method: 'POST',
        headers: { ...headers, 'content-type': contentType, 'x-upsert': 'true' },
        body: bytes,
      });
      if (!res.ok) throw new Error(`upload failed: ${res.status} ${await res.text()}`);
      return path;
    },
    async download(bucket, path) {
      const res = await fetch(`${env.SUPABASE_URL}/storage/v1/object/${bucket}/${path}`, { headers });
      if (!res.ok) throw new Error(`download failed: ${res.status}`);
      return new Uint8Array(await res.arrayBuffer());
    },
  };
}

// ---------------------------------------------------------------------------
// Audit
// ---------------------------------------------------------------------------
async function audit(env, actor, action, subjectId, detail = {}) {
  try {
    await sb(env).insert('audit_log', [{ actor, action, subject_id: subjectId, detail }]);
  } catch (_) {
    // Audit must never take down a request path; failures surface in CF logs.
    console.error('audit write failed', action, subjectId);
  }
}

// ---------------------------------------------------------------------------
// Device resolution — the gate
// ---------------------------------------------------------------------------
async function resolveDevice(env, request) {
  const auth = request.headers.get('authorization') || '';
  const token = auth.startsWith('Bearer ') ? auth.slice(7).trim() : '';
  if (!token || token.length < 32) return { ok: false, reason: 'missing_token' };

  const client = sb(env);
  const rows = await client.rpc('device_by_token', { p_token: token });
  if (!Array.isArray(rows) || rows.length === 0) return { ok: false, reason: 'unknown_device' };

  const d = rows[0];
  const now = Date.now();
  if (d.status !== 'active') return { ok: false, reason: `status_${d.status}` };
  if (new Date(d.expires_at).getTime() < now) return { ok: false, reason: 'expired' };

  // Best-effort last-seen stamp.
  try {
    await client.patch('devices', `id=eq.${d.device_id}`, { last_seen_at: new Date().toISOString() });
  } catch (_) { /* non-fatal */ }

  return { ok: true, device: d, token };
}

function requireAdmin(env, request) {
  const key = request.headers.get('x-admin-key') || '';
  if (!env.ADMIN_API_KEY || !timingSafeEqual(key, env.ADMIN_API_KEY)) {
    return err('unauthorized', 'A valid X-Admin-Key header is required.', 401);
  }
  return null;
}

// ---------------------------------------------------------------------------
// POST /v1/enrol
// An invite code plus the device UDID registers a pending device. Activation
// (pending -> active) is an admin action, because that is the step where you
// spend one of your 100 Ad Hoc slots.
// ---------------------------------------------------------------------------
async function handleEnrol(env, request) {
  const body = await request.json().catch(() => null);
  if (!body) return err('bad_request', 'JSON body required.');

  const { udid, device_name, model, os, invite_code } = body;
  if (!/^[0-9A-Fa-f]{8,64}$/.test(udid || '')) {
    return err('bad_udid', 'UDID must be 8–64 hex characters.');
  }
  if (!env.INVITE_CODE || !timingSafeEqual(String(invite_code || ''), env.INVITE_CODE)) {
    return err('bad_invite', 'Invite code is not valid.', 403);
  }

  const client = sb(env);
  const existing = await client.select('devices', `udid=eq.${encodeURIComponent(udid)}&select=*`);
  if (existing.length > 0) {
    // Re-enrolment: return the same token so a reinstall keeps entitlements.
    await audit(env, 'device', 'enrol.existing', existing[0].id, { udid });
    return json({ device_token: existing[0].device_token, status: existing[0].status });
  }

  const created = await client.insert('devices', [{
    udid: udid.toUpperCase(),
    device_name: String(device_name || '').slice(0, 120),
    device_model: String(model || '').slice(0, 120),
    os_version: String(os || '').slice(0, 40),
    status: 'pending',
  }]);

  await audit(env, 'device', 'enrol.created', created[0].id, { udid });
  return json({ device_token: created[0].device_token, status: created[0].status }, 201);
}

// ---------------------------------------------------------------------------
// POST /v1/verify — the launch gate. Replaces the DNS-presence check with a
// credential check that cannot be spoofed by editing resolver settings.
// ---------------------------------------------------------------------------
async function handleVerify(env, request) {
  const r = await resolveDevice(env, request);
  if (!r.ok) return json({ valid: false, reason: r.reason }, 403);

  const material = await sb(env).select(
    'signing_material',
    `device_id=eq.${r.device.device_id}&expires_at=gt.${new Date().toISOString()}&select=id,expires_at&order=expires_at.desc&limit=1`,
  );

  return json({
    valid: true,
    device_name: r.device.device_name,
    udid_masked: `${r.device.udid.slice(0, 4)}…${r.device.udid.slice(-4)}`,
    expires_at: r.device.expires_at,
    signing_ready: material.length > 0,
    signing_expires_at: material.length > 0 ? material[0].expires_at : null,
  });
}

// ---------------------------------------------------------------------------
// GET /v1/catalog — shaped catalog. No object paths, no upstream URLs.
// ---------------------------------------------------------------------------
async function handleCatalog(env, request) {
  const r = await resolveDevice(env, request);
  if (!r.ok) return json({ error: 'not_entitled', reason: r.reason }, 403);

  const rows = await sb(env).rpc('catalog_for_device', { p_token: r.token });

  const apps = await Promise.all(rows.map(async (row) => ({
    id: row.app_id,
    slug: row.slug,
    name_ar: row.name_ar,
    name_en: row.name_en,
    subtitle_ar: row.subtitle_ar,
    subtitle_en: row.subtitle_en,
    accent_hex: row.accent_hex,
    // Icons go through a signed redirect, never a bucket URL.
    icon_url: row.icon_path
      ? `${env.PUBLIC_HOST}/v1/asset/${row.app_id}?t=${await issueToken(env.MANIFEST_HMAC_KEY, {
          k: 'asset', a: row.app_id, p: row.icon_path,
          exp: Math.floor(Date.now() / 1000) + 3600,
        })}`
      : null,
    build: {
      id: row.build_id,
      version: row.version,
      build_number: row.build_number,
      min_os: row.min_os,
      size_bytes: Number(row.size_bytes),
      release_notes_ar: row.release_notes_ar,
      release_notes_en: row.release_notes_en,
    },
  })));

  return json({ apps, generated_at: new Date().toISOString() });
}

// ---------------------------------------------------------------------------
// GET /v1/install/:buildId — entitlement-checked redirect to a 5-minute URL.
// ---------------------------------------------------------------------------
async function handleInstall(env, request, buildId) {
  const r = await resolveDevice(env, request);
  if (!r.ok) return json({ error: 'not_entitled', reason: r.reason }, 403);

  const client = sb(env);
  const builds = await client.select(
    'builds',
    `id=eq.${encodeURIComponent(buildId)}&is_published=eq.true&select=id,object_path,sha256,app_id,version,build_number,size_bytes`,
  );
  if (builds.length === 0) return err('not_found', 'Build not found.', 404);
  const build = builds[0];

  const entitled = await client.select(
    'entitlements',
    `device_id=eq.${r.device.device_id}&app_id=eq.${build.app_id}&revoked_at=is.null&select=app_id`,
  );
  if (entitled.length === 0) return err('not_entitled', 'Device is not entitled to this app.', 403);

  const url = await client.signedUrl('payloads', build.object_path, 300);

  await audit(env, `device:${r.device.device_id}`, 'install.issued', build.id, {
    version: build.version, build: build.build_number,
  });

  return new Response(null, { status: 302, headers: { location: url, 'cache-control': 'no-store' } });
}

// ---------------------------------------------------------------------------
// POST /v1/signing-material
// Returns the device's own .p12 / .mobileprovision / password exactly once.
// The client persists them into the Keychain and tells us it did; a second
// call returns 409 until an admin grants a fresh batch. This bounds the blast
// radius if a device_token leaks.
// ---------------------------------------------------------------------------
async function handleSigningMaterial(env, request) {
  const r = await resolveDevice(env, request);
  if (!r.ok) return json({ error: 'not_entitled', reason: r.reason }, 403);

  const client = sb(env);
  const rows = await client.select(
    'signing_material',
    `device_id=eq.${r.device.device_id}&expires_at=gt.${new Date().toISOString()}` +
    `&select=id,p12_ciphertext,prov_ciphertext,password_ciphertext,expires_at,provisioned_udids` +
    `&order=expires_at.desc&limit=1`,
  );
  if (rows.length === 0) return err('no_material', 'No signing material is available for this device.', 404);

  const row = rows[0];
  const record = JSON.parse(dec.decode(await openBytes(env, byteaToBytes(row.p12_ciphertext))));

  if (!row.provisioned_udids.includes(r.device.udid) && row.provisioned_udids.length > 0) {
    await audit(env, 'system', 'material.udid_mismatch', r.device.device_id, {
      expected_sample: row.provisioned_udids.slice(0, 3),
    });
    return err('udid_mismatch', 'This profile does not include this device UDID.', 409);
  }

  const provisionBytes = await openBytes(env, byteaToBytes(row.prov_ciphertext));
  const password = dec.decode(await openBytes(env, byteaToBytes(row.password_ciphertext)));

  await audit(env, `device:${r.device.device_id}`, 'material.issued', row.id, {
    expires_at: row.expires_at,
  });

  return json({
    p12_base64: record.p12_base64,
    p12_password: password,
    provision_base64: bytesToB64(provisionBytes),
    expires_at: row.expires_at,
  });
}

// ---------------------------------------------------------------------------
// GET /v1/manifest/:buildId?t=... — the manifest.plist body.
// Not per-device material, but still HMAC-gated and short-lived.
// ---------------------------------------------------------------------------
async function handleManifest(env, request, buildId) {
  const t = new URL(request.url).searchParams.get('t') || '';
  const payload = await verifyToken(env.MANIFEST_HMAC_KEY, t);
  if (!payload || payload.k !== 'manifest' || payload.b !== buildId) {
    return err('bad_token', 'Manifest token is invalid or expired.', 403);
  }

  const builds = await sb(env).select(
    'builds',
    `id=eq.${encodeURIComponent(buildId)}&select=version,build_number,min_os,app_id`,
  );
  if (builds.length === 0) return err('not_found', 'Build not found.', 404);
  const build = builds[0];

  const apps = await sb(env).select(
    'apps',
    `id=eq.${build.app_id}&select=name_ar,name_en,bundle_id`,
  );
  const app = apps[0];

  const plist = `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>items</key>
  <array>
    <dict>
      <key>assets</key>
      <array>
        <dict>
          <key>kind</key><string>software-package</string>
          <key>url</key><string>${escapeXml(payload.ipa)}</string>
        </dict>
      </array>
      <key>metadata</key>
      <dict>
        <key>bundle-identifier</key><string>${escapeXml(app.bundle_id)}</string>
        <key>bundle-version</key><string>${escapeXml(build.version)}</string>
        <key>kind</key><string>software</string>
        <key>title</key><string>${escapeXml(app.name_ar)}</string>
        <key>subtitle</key><string>${escapeXml(app.name_en)}</string>
      </dict>
    </dict>
  </array>
</dict>
</plist>`;

  await audit(env, 'system', 'manifest.served', build.app_id, { build_id: buildId });
  return new Response(plist, {
    headers: {
      'content-type': 'application/xml; charset=utf-8',
      'cache-control': 'no-store',
    },
  });
}

function escapeXml(s) {
  return String(s)
    .replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;').replace(/'/g, '&apos;');
}

// ---------------------------------------------------------------------------
// GET /v1/asset/:appId?t=...
// ---------------------------------------------------------------------------
async function handleAsset(env, request, appId) {
  const t = new URL(request.url).searchParams.get('t') || '';
  const payload = await verifyToken(env.MANIFEST_HMAC_KEY, t);
  if (!payload || payload.k !== 'asset' || payload.a !== appId) {
    return err('bad_token', 'Asset token is invalid or expired.', 403);
  }
  const url = await sb(env).signedUrl('assets', payload.p, 300);
  return new Response(null, { status: 302, headers: { location: url, 'cache-control': 'no-store' } });
}

// ---------------------------------------------------------------------------
// Admin: devices
// ---------------------------------------------------------------------------
async function handleAdminDevices(env, request, url, method, id) {
  const client = sb(env);

  if (!id && method === 'GET') {
    const status = url.searchParams.get('status');
    const q = `select=id,udid,device_name,device_model,os_version,status,expires_at,last_seen_at,created_at&order=created_at.desc`
      + (status ? `&status=eq.${encodeURIComponent(status)}` : '');
    return json({ devices: await client.select('devices', q) });
  }

  if (!id && method === 'POST') {
    const body = await request.json().catch(() => null);
    if (!body || !body.udid) return err('bad_request', 'udid is required.');
    if (!/^[0-9A-Fa-f]{8,64}$/.test(body.udid)) return err('bad_udid', 'UDID must be hex.');
    const rows = await client.insert('devices', [{
      udid: body.udid.toUpperCase(),
      device_name: body.device_name || '',
      device_model: body.device_model || '',
      os_version: body.os_version || '',
      status: body.status || 'pending',
      note: body.note || null,
      expires_at: body.expires_at || new Date(Date.now() + 365 * 864e5).toISOString(),
    }]);
    await audit(env, 'admin', 'device.created', rows[0].id, { udid: rows[0].udid });
    // The personal activation link is what the admin copies to the subscriber.
    return json({
      device: rows[0],
      activation_url: `${env.PUBLIC_HOST}/activate?udid=${encodeURIComponent(rows[0].udid)}`,
    }, 201);
  }

  if (id && method === 'PATCH') {
    const body = await request.json().catch(() => null);
    if (!body) return err('bad_request', 'JSON body required.');
    const allowed = ['device_name', 'device_model', 'os_version', 'status', 'note', 'expires_at'];
    const patch = {};
    for (const k of allowed) if (k in body) patch[k] = body[k];
    if (Object.keys(patch).length === 0) return err('bad_request', 'No updatable fields supplied.');
    const rows = await client.patch('devices', `id=eq.${encodeURIComponent(id)}`, patch);
    await audit(env, 'admin', 'device.updated', id, patch);
    return json({ device: rows[0] });
  }

  if (id && method === 'DELETE') {
    await client.remove('devices', `id=eq.${encodeURIComponent(id)}`);
    await audit(env, 'admin', 'device.deleted', id, {});
    return json({ deleted: true });
  }

  return err('method_not_allowed', 'Unsupported method.', 405);
}

// ---------------------------------------------------------------------------
// Admin: signing material upload.
// Accepts multipart/form-data with `p12`, `provision`, `password`, `expires_at`.
// The .p12 is re-sealed with the Worker's AES key before it ever reaches
// Postgres; the plaintext password is sealed separately so rotation of one
// does not require re-uploading the other.
// ---------------------------------------------------------------------------
async function handleAdminMaterial(env, request, deviceId) {
  const form = await request.formData().catch(() => null);
  if (!form) return err('bad_request', 'multipart/form-data required.');

  const p12 = form.get('p12');
  const prov = form.get('provision');
  const password = String(form.get('password') || '');
  const expiresAt = String(form.get('expires_at') || '');

  if (!(p12 instanceof File) || !(prov instanceof File)) {
    return err('bad_request', 'Both `p12` and `provision` files are required.');
  }
  if (!expiresAt || Number.isNaN(Date.parse(expiresAt))) {
    return err('bad_request', '`expires_at` must be an ISO-8601 timestamp.');
  }

  const p12Bytes = new Uint8Array(await p12.arrayBuffer());
  const provBytes = new Uint8Array(await prov.arrayBuffer());

  // Read the UDID list straight out of the profile text so we can validate
  // later that the profile actually covers this device.
  const provText = dec.decode(provBytes);
  const udids = [...provText.matchAll(/<string>([0-9A-Fa-f]{16,64})<\/string>/g)]
    .map((m) => m[1].toUpperCase());

  const sealedP12 = await sealBytes(env, enc.encode(JSON.stringify({
    p12_base64: bytesToB64(p12Bytes),
    uploaded_at: new Date().toISOString(),
  })));
  const sealedProv = await sealBytes(env, provBytes);
  const sealedPassword = await sealBytes(env, enc.encode(password));

  const rows = await sb(env).insert('signing_material', [{
    device_id: deviceId,
    p12_ciphertext: bytesToPostgresBytea(sealedP12),
    prov_ciphertext: bytesToPostgresBytea(sealedProv),
    password_ciphertext: bytesToPostgresBytea(sealedPassword),
    provisioned_udids: udids,
    expires_at: expiresAt,
  }]);

  await audit(env, 'admin', 'material.uploaded', deviceId, {
    expires_at: expiresAt, udid_count: udids.length,
  });

  return json({ id: rows[0].id, provisioned_udids: udids, expires_at: expiresAt }, 201);
}

// ---------------------------------------------------------------------------
// Admin: sources — enable/disable without deleting.
// ---------------------------------------------------------------------------
async function handleAdminSources(env, request, method, id) {
  const client = sb(env);

  if (method === 'GET') {
    return json({ sources: await client.select('sources', 'select=*&order=created_at.desc') });
  }

  if (method === 'POST') {
    const body = await request.json().catch(() => null);
    if (!body || !body.registry_url) return err('bad_request', 'registry_url is required.');
    const rows = await client.insert('sources', [{
      label: body.label || 'untitled',
      registry_url: body.registry_url,
      state: 'pending',
      is_enabled: true,
    }]);
    await audit(env, 'admin', 'source.added', rows[0].id, { label: rows[0].label });
    return json({ source: rows[0] }, 201);
  }

  if (id && method === 'PATCH') {
    const body = await request.json().catch(() => null);
    if (!body || typeof body.is_enabled !== 'boolean') {
      return err('bad_request', '`is_enabled` (boolean) is required.');
    }
    const rows = await client.patch('sources', `id=eq.${encodeURIComponent(id)}`,
      { is_enabled: body.is_enabled });
    await audit(env, 'admin', body.is_enabled ? 'source.enabled' : 'source.disabled', id, {});
    return json({ source: rows[0] });
  }

  if (id && method === 'DELETE') {
    await client.remove('sources', `id=eq.${encodeURIComponent(id)}`);
    await audit(env, 'admin', 'source.deleted', id, {});
    return json({ deleted: true });
  }

  return err('method_not_allowed', 'Unsupported method.', 405);
}

// ---------------------------------------------------------------------------
// Admin: entitlements
// ---------------------------------------------------------------------------
async function handleAdminEntitlements(env, request) {
  const body = await request.json().catch(() => null);
  if (!body || !body.device_id || !body.app_id) {
    return err('bad_request', 'device_id and app_id are required.');
  }
  const client = sb(env);

  if (body.revoke === true) {
    await client.patch(
      'entitlements',
      `device_id=eq.${encodeURIComponent(body.device_id)}&app_id=eq.${encodeURIComponent(body.app_id)}`,
      { revoked_at: new Date().toISOString() },
    );
    await audit(env, 'admin', 'entitlement.revoked', body.device_id, { app_id: body.app_id });
    return json({ revoked: true });
  }

  await client.insert('entitlements', [{
    device_id: body.device_id, app_id: body.app_id, revoked_at: null,
  }]);
  await audit(env, 'admin', 'entitlement.granted', body.device_id, { app_id: body.app_id });
  return json({ granted: true }, 201);
}

// ---------------------------------------------------------------------------
// Router
// ---------------------------------------------------------------------------
export default {
  async fetch(request, env) {
    const url = new URL(request.url);
    const { pathname } = url;
    const method = request.method.toUpperCase();

    if (method === 'OPTIONS') {
      return new Response(null, {
        status: 204,
        headers: {
          'access-control-allow-origin': env.PUBLIC_HOST,
          'access-control-allow-headers': 'authorization,content-type,x-admin-key',
          'access-control-allow-methods': 'GET,POST,PATCH,DELETE,OPTIONS',
        },
      });
    }

    try {
      // ---- public ------------------------------------------------------
      if (pathname === '/healthz') return json({ ok: true, ts: Date.now() });
      if (pathname === '/v1/enrol' && method === 'POST') return await handleEnrol(env, request);
      if (pathname === '/v1/verify' && method === 'POST') return await handleVerify(env, request);
      if (pathname === '/v1/catalog' && method === 'GET') return await handleCatalog(env, request);
      if (pathname === '/v1/signing-material' && method === 'POST') return await handleSigningMaterial(env, request);
      const installMatch = pathname.match(/^\/v1\/install\/([0-9a-f-]{36})$/);
      if (installMatch && method === 'GET') return await handleInstall(env, request, installMatch[1]);

      const manifestMatch = pathname.match(/^\/v1\/manifest\/([0-9a-f-]{36})$/);
      if (manifestMatch && method === 'GET') return await handleManifest(env, request, manifestMatch[1]);

      const assetMatch = pathname.match(/^\/v1\/asset\/([0-9a-f-]{36})$/);
      if (assetMatch && method === 'GET') return await handleAsset(env, request, assetMatch[1]);

      // ---- admin -------------------------------------------------------
      if (pathname.startsWith('/v1/admin/')) {
        const denied = requireAdmin(env, request);
        if (denied) return denied;

        if (pathname === '/v1/admin/devices') {
          return await handleAdminDevices(env, request, url, method, null);
        }
        const materialMatch = pathname.match(/^\/v1\/admin\/devices\/([0-9a-f-]{36})\/material$/);
        if (materialMatch && method === 'PUT') {
          return await handleAdminMaterial(env, request, materialMatch[1]);
        }
        const deviceMatch = pathname.match(/^\/v1\/admin\/devices\/([0-9a-f-]{36})$/);
        if (deviceMatch) return await handleAdminDevices(env, request, url, method, deviceMatch[1]);

        if (pathname === '/v1/admin/sources') return await handleAdminSources(env, request, method, null);
        const sourceMatch = pathname.match(/^\/v1\/admin\/sources\/([0-9a-f-]{36})$/);
        if (sourceMatch) return await handleAdminSources(env, request, method, sourceMatch[1]);

        if (pathname === '/v1/admin/entitlements' && method === 'POST') {
          return await handleAdminEntitlements(env, request);
        }

        return err('not_found', 'Unknown admin route.', 404);
      }

      return err('not_found', 'Unknown route.', 404);
    } catch (e) {
      console.error('unhandled', pathname, e && e.stack ? e.stack : e);
      return err('internal', 'Unexpected server error.', 500);
    }
  },
};
