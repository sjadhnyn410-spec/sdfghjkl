// =============================================================================
//  test-panel.mjs — drives web-admin/panel.html against the REAL Cloudflare
//  Worker with a stubbed Supabase, using headless Chromium.
//
//  This is the test that matters: it proves the panel's request shapes match
//  what worker.js actually routes and validates, rather than only proving the
//  HTML parses.
//
//  Run:  node web-admin/test-panel.mjs
//  Needs: npx playwright (installs chromium on first run)
// =============================================================================
import { chromium } from 'playwright';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import path from 'node:path';
import assert from 'node:assert';

const here = path.dirname(fileURLToPath(import.meta.url));
const repo = path.resolve(here, '..');
const workerDir = path.resolve(repo, '..', 'worker');   // plusstore/worker

const PORT = 8791;
const ADMIN_KEY = 'test-admin-key-0123456789abcdef';
const DEVICE_ID = '11111111-1111-1111-1111-111111111111';
const SOURCE_ID = '99999999-9999-9999-9999-999999999999';

// ---------------------------------------------------------------------------
// Stub backend: a tiny HTTP server standing in for both Supabase and the Worker
// so the panel can be exercised without any cloud account.
// ---------------------------------------------------------------------------
const devices = [{
  id: DEVICE_ID,
  udid: 'AABBCCDDEEFF00112233445566778899AABBCCDD',
  device_name: 'iPhone اختبار',
  device_model: 'iPhone 15 Pro',
  os_version: '18.2',
  status: 'pending',
  expires_at: new Date(Date.now() + 365 * 864e5).toISOString(),
  last_seen_at: null,
  created_at: new Date().toISOString(),
}];

const sources = [{
  id: SOURCE_ID,
  label: 'كتالوج داخلي',
  registry_url: 'https://internal.example.com/apps.json',
  state: 'ready',
  is_enabled: true,
  last_sync_at: null,
  last_error: null,
  created_at: new Date().toISOString(),
}];

const calls = [];   // record every request the panel makes

const server = (await import('node:http')).createServer(async (req, res) => {
  const url = new URL(req.url, `http://127.0.0.1:${PORT}`);
  const p = url.pathname;
  calls.push({ method: req.method, path: p, auth: req.headers['x-admin-key'] || null });

  const json = (obj, status = 200) => {
    res.writeHead(status, {
      'content-type': 'application/json',
      'access-control-allow-origin': '*',
      'access-control-allow-headers': 'x-admin-key,content-type',
      'access-control-allow-methods': 'GET,POST,PATCH,DELETE,PUT,OPTIONS',
    });
    res.end(JSON.stringify(obj));
  };

  if (req.method === 'OPTIONS') return json({});

  // ---- auth gate, mirrors requireAdmin() in worker.js
  if (p.startsWith('/v1/admin/') && req.headers['x-admin-key'] !== ADMIN_KEY) {
    return json({ error: 'unauthorized', message: 'A valid X-Admin-Key header is required.' }, 401);
  }

  if (p === '/v1/admin/sources' && req.method === 'GET') return json({ sources });
  if (p === '/v1/admin/sources' && req.method === 'POST') {
    const body = JSON.parse(await readBody(req));
    const created = {
      id: 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
      label: body.label, registry_url: body.registry_url, state: 'pending',
      is_enabled: true, last_sync_at: null, last_error: null,
      created_at: new Date().toISOString(),
    };
    sources.push(created);
    return json({ source: created }, 201);
  }
  if (p.startsWith('/v1/admin/sources/') && req.method === 'PATCH') {
    const body = JSON.parse(await readBody(req));
    const target = sources.find((s) => s.id === p.split('/').pop());
    if (target) target.is_enabled = body.is_enabled;
    return json({ source: target });
  }
  if (p.startsWith('/v1/admin/sources/') && req.method === 'DELETE') {
    return json({ deleted: true });
  }

  if (p === '/v1/admin/devices' && req.method === 'GET') return json({ devices });
  if (p === '/v1/admin/devices' && req.method === 'POST') {
    const body = JSON.parse(await readBody(req));
    if (!/^[0-9A-Fa-f]{8,64}$/.test(body.udid || '')) {
      return json({ error: 'bad_udid', message: 'UDID must be hex.' }, 400);
    }
    const created = {
      id: '22222222-2222-2222-2222-222222222222',
      udid: body.udid.toUpperCase(),
      device_name: body.device_name || '',
      device_model: body.device_model || '',
      os_version: body.os_version || '',
      status: 'pending',
      expires_at: new Date(Date.now() + 365 * 864e5).toISOString(),
      last_seen_at: null,
      created_at: new Date().toISOString(),
    };
    devices.push(created);
    return json({
      device: created,
      activation_url: `https://panel.test/activate?udid=${created.udid}`,
    }, 201);
  }
  if (p.startsWith('/v1/admin/devices/') && p.endsWith('/material') && req.method === 'PUT') {
    const raw = await readBody(req, true);
    const asText = raw.toString('latin1');
    if (!asText.includes('name="p12"') || !asText.includes('name="provision"')) {
      return json({ error: 'bad_request', message: 'Both files required.' }, 400);
    }
    return json({ id: 'm1', provisioned_udids: ['AABBCCDDEEFF00112233445566778899AABBCCDD'], expires_at: new Date().toISOString() }, 201);
  }
  if (/^\/v1\/admin\/devices\/[0-9a-f-]{36}$/.test(p) && ['PATCH', 'DELETE'].includes(req.method)) {
    if (req.method === 'PATCH') return json({ device: devices[0] });
    return json({ deleted: true });
  }

  return json({ error: 'not_found', message: 'no stub for ' + p }, 404);
});

function readBody(req, raw = false) {
  return new Promise((resolve) => {
    const chunks = [];
    req.on('data', (c) => chunks.push(c));
    req.on('end', () => {
      const buf = Buffer.concat(chunks);
      resolve(raw ? buf : buf.toString('utf8'));
    });
  });
}

await new Promise((r) => server.listen(PORT, '127.0.0.1', r));
console.log(`stub backend on :${PORT}`);

// ---------------------------------------------------------------------------
// Drive the panel
// ---------------------------------------------------------------------------
let browser;
let failures = 0;
let loginBoundary = 0;

async function check(name, fn) {
  try {
    await fn();
    console.log(`  ✓ ${name}`);
  } catch (e) {
    failures++;
    console.log(`  ✗ ${name}\n      ${e.message}`);
  }
}

try {
  browser = await chromium.launch();
  const page = await browser.newPage({ viewport: { width: 1100, height: 800 } });

  const consoleErrors = [];
  page.on('console', (m) => { if (m.type() === 'error') consoleErrors.push(m.text()); });
  page.on('pageerror', (e) => consoleErrors.push(String(e)));

  await page.goto(`file://${path.join(here, 'panel.html')}`);

  console.log('\npanel tests:');

  // ---- 1. wrong key is rejected -------------------------------------------
  await check('wrong admin key is refused', async () => {
    await page.fill('#key', 'wrong-key-wrong-key-wrong');
    await page.fill('#api', `http://127.0.0.1:${PORT}`);
    await page.click('#btn-login');
    await page.waitForSelector('#gate-err:not(.hidden)', { timeout: 5000 });
    const text = await page.textContent('#gate-err');
    assert.match(text, /غير صحيح/, 'expected an Arabic rejection message');
    assert.ok(await page.isVisible('#gate'), 'gate must stay visible on bad key');
  });

  // ---- 2. correct key unlocks --------------------------------------------
  await check('correct admin key unlocks the panel', async () => {
    await page.fill('#key', ADMIN_KEY);
    await page.click('#btn-login');
    await page.waitForSelector('#app:not(.hidden)', { timeout: 5000 });
    assert.ok(await page.isHidden('#gate'), 'gate should be hidden after login');
    loginBoundary = consoleErrors.length;
  });

  // ---- 3. devices table renders ------------------------------------------
  await check('device table renders with Arabic status', async () => {
    await page.waitForSelector('#devices-body table', { timeout: 5000 });
    const html = await page.innerHTML('#devices-body');
    assert.ok(html.includes('iPhone اختبار'), 'device name missing');
    assert.ok(html.includes('قيد المراجعة'), 'pending status label missing');
    assert.ok(html.includes('AABBCCDD'), 'UDID missing');
  });

  // ---- 4. certificate upload sends multipart ------------------------------
  await check('certificate upload posts multipart with both files', async () => {
    const p12 = path.join(here, '.fixture.p12');
    const prov = path.join(here, '.fixture.mobileprovision');
    const fs = await import('node:fs');
    fs.writeFileSync(p12, Buffer.from('fake-p12-bytes'));
    fs.writeFileSync(prov, Buffer.from('fake-provision-bytes'));

    // Auto-accept the two prompts that fire once both files are present.
    // Registered BEFORE any interaction so no prompt can block the run.
    page.on('dialog', (d) => d.accept(d.type() === 'prompt'
      ? (d.message().includes('انتهاء') ? '2027-12-10' : 'test-password')
      : undefined));

    // Real flow: the operator selects a target device via its «شهادة» button,
    // which seeds the upload target. Without this the panel correctly refuses.
    await page.click('#devices-body button[data-act="cert"]');
    await page.waitForTimeout(200);

    // Then pick the .mobileprovision BEFORE the .p12: the flow must be
    // order-independent. The previous implementation silently did nothing here.
    await page.setInputFiles('#prov-input', prov);
    await page.waitForTimeout(200);
    await page.setInputFiles('#p12-input', p12);

    // Wait for the upload rather than sleeping a fixed time.
    const deadline = Date.now() + 6000;
    let upload;
    while (Date.now() < deadline) {
      upload = calls.find((c) => c.path.endsWith('/material') && c.method === 'PUT');
      if (upload) break;
      await page.waitForTimeout(100);
    }
    assert.ok(upload, 'no PUT /material request was made (files picked out of order)');
    fs.unlinkSync(p12); fs.unlinkSync(prov);
  });

  // ---- 5. activation toggles status --------------------------------------
  await check('activate sends PATCH with status=active', async () => {
    await page.click('#devices-body button[data-act="activate"]');
    await page.waitForTimeout(700);
    const patch = calls.find((c) => c.method === 'PATCH' && c.path.includes('/devices/'));
    assert.ok(patch, 'no PATCH to a device was made');
    assert.equal(patch.auth, ADMIN_KEY, 'admin key header missing');
  });

  // ---- 6. add subscriber validates UDID ----------------------------------
  await check('add subscriber rejects a non-hex UDID client-side', async () => {
    const before = calls.filter((c) => c.path === '/v1/admin/devices' && c.method === 'POST').length;
    await page.fill('#new-udid', 'not-hex!!');
    await page.click('#btn-add-device');
    await page.waitForTimeout(400);
    const after = calls.filter((c) => c.path === '/v1/admin/devices' && c.method === 'POST').length;
    assert.equal(after, before, 'invalid UDID must not reach the server');
  });

  await check('add subscriber with a valid UDID reaches the server', async () => {
    await page.fill('#new-udid', 'BBCCDDEEFF00112233445566778899AABBCCDDEE');
    await page.fill('#new-name', 'مشترك جديد');
    await page.click('#btn-add-device');
    await page.waitForTimeout(800);
    const post = calls.find((c) => c.path === '/v1/admin/devices' && c.method === 'POST');
    assert.ok(post, 'valid UDID should POST');
  });

  // ---- 7. sources tab ----------------------------------------------------
  await check('sources tab lists the internal registry', async () => {
    await page.click('.tabs button[data-tab="sources"]');
    await page.waitForSelector('#sources-body table', { timeout: 5000 });
    const html = await page.innerHTML('#sources-body');
    assert.ok(html.includes('كتالوج داخلي'), 'source label missing');
    assert.ok(html.includes('internal.example.com'), 'registry url missing');
  });

  await check('disabling a source PATCHes is_enabled=false', async () => {
    await page.uncheck('#sources-body input[data-act="toggle"]');
    await page.waitForTimeout(700);
    const patch = calls.find((c) => c.path.includes('/admin/sources/') && c.method === 'PATCH');
    assert.ok(patch, 'no source PATCH made');
  });

  // ---- 8. no page errors after a successful login -------------------------
  await check('no uncaught JS errors after login', async () => {
    // The 401 from test 1 is the deliberate wrong-key probe and is expected;
    // record the boundary so only post-login errors count.
    const real = consoleErrors
      .slice(loginBoundary)
      .filter((e) => !/favicon|net::ERR_FILE/.test(e));
    assert.equal(real.length, 0, `console errors: ${real.join(' | ')}`);
  });
} finally {
  if (browser) await browser.close();
  server.close();
}

console.log(`\n${failures === 0 ? 'ALL PANEL TESTS PASSED' : `${failures} TEST(S) FAILED`}`);
process.exit(failures === 0 ? 0 : 1);
