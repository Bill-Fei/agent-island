import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';
const code = fs.readFileSync(new URL('../site/_worker.js', import.meta.url), 'utf8');
const worker = (await import(`data:text/javascript;base64,${Buffer.from(code).toString('base64')}`)).default;
let rows = [], pending = [];
const env = { ANALYTICS_DB: {
  prepare: sql => ({ bind: (...values) => ({ sql, values }) }),
  batch: async statements => { rows.push(statements[0].values); }
}, ASSETS: { fetch: async () => new Response('installer', {status: 200}) } };
const ctx = {waitUntil: promise => pending.push(promise)};
function req(body, headers = {}, pathname = '/api/analytics', method = 'POST') {
  const request = new Request(`https://agent-island.pages.dev${pathname}`, {
    method, headers: {'Origin': 'https://agent-island.pages.dev', 'Content-Type': 'application/json', ...headers},
    ...(method === 'POST' ? {body: typeof body === 'string' ? body : JSON.stringify(body)} : {})
  });
  Object.defineProperty(request, 'cf', {value: {country: 'CN'}});
  return request;
}
const event = {event: 'click', target: 'download_hero', source: 'direct', test: true};
assert.equal((await worker.fetch(req(event), env, ctx)).status, 204);
assert.equal(rows.length, 1); assert.equal(rows[0][3], 'CN'); assert.equal(rows[0][6], 'test');
assert.equal((await worker.fetch(req(event, {Origin: 'https://evil.example'}), env, ctx)).status, 403);
assert.equal((await worker.fetch(req({...event, target: 'private content'}), env, ctx)).status, 400);
assert.equal((await worker.fetch(req({...event, source: 'https://private.example/path'}), env, ctx)).status, 400);
assert.equal((await worker.fetch(req({event: 'visible_time', bucket: '30_59s', source: 'direct', test: true}), env, ctx)).status, 204);
assert.equal(rows.at(-1)[1], 'visible_time'); assert.equal(rows.at(-1)[2], '30_59s');
assert.equal((await worker.fetch(req({event: 'scroll_depth', bucket: '101', source: 'direct', test: true}), env, ctx)).status, 400);
assert.equal((await worker.fetch(req('x'.repeat(1025)), env, ctx)).status, 413);
for (const header of [{DNT: '1'}, {'Sec-GPC': '1'}, {'User-Agent': 'Googlebot'}]) {
  const n = rows.length;
  assert.equal((await worker.fetch(req(event, header), env, ctx)).status, 204);
  assert.equal(rows.length, n);
}
// Language versions: page_view carries the page, unknown values fold into the Chinese page.
for (const [target, stored] of [['en', 'en'], ['', ''], ['de', ''], [undefined, '']]) {
  assert.equal((await worker.fetch(req({event: 'page_view', target, source: 'direct', test: true}), env, ctx)).status, 204);
  assert.equal(rows.at(-1)[2], stored);
}
for (const target of ['lang_switch', 'lang_hint', 'lang_hint_close']) {
  assert.equal((await worker.fetch(req({...event, target}), env, ctx)).status, 204);
  assert.equal(rows.at(-1)[2], target);
}
assert.equal((await worker.fetch(req(event), {...env, ANALYTICS_DB: null}, ctx)).status, 503);
let n = rows.length;
for (const method of ['HEAD', 'GET']) {
  await worker.fetch(req(null, method === 'GET' ? {Range: 'bytes=100-200'} : {}, '/download/Agent-Island-0.3.1.dmg', method), env, ctx);
}
await Promise.all(pending); assert.equal(rows.length, n);
await worker.fetch(req(null, {Range: 'bytes=0-200'}, '/download/Agent-Island-0.3.1.dmg?analytics_test=1', 'GET'), env, ctx);
await Promise.all(pending); assert.equal(rows.length, n + 1); assert.equal(rows.at(-1)[1], 'download_request');
const browserCode = fs.readFileSync(new URL('../site/analytics.js', import.meta.url), 'utf8');
for (const optout of [false, true]) {
  let requests = [], listener;
  const context = {navigator: {doNotTrack: optout ? '1' : '0'}, URL, URLSearchParams,
    location: {protocol: 'https:', search: '?analytics_test=1', hostname: 'agent-island.pages.dev'},
    document: {referrer: '', addEventListener: (name, fn) => {listener = fn}},
    window: {SITE: {dmgUrl: 'download/Agent-Island-0.3.1.dmg'}},
    fetch: (url, options) => {requests.push(JSON.parse(options.body)); return Promise.resolve()}};
  vm.runInNewContext(browserCode, context);
  assert.equal(requests.length, optout ? 0 : 1);
  if (!optout) assert.equal(requests[0].target, '');  // no lang attribute → Chinese page
  if (!optout) {
    listener({target: {closest: () => ({id: 'dmgLink', getAttribute: () => null, matches: () => true})}});
    assert.equal(requests[1].target, 'download_section');
    assert.equal(requests[1].test, true);
  }
}
console.log('Site analytics tests passed: collection, privacy opt-outs, validation, downloads, frontend.');

// The English page reports itself, and the language controls report their clicks.
{
  let requests = [], listener;
  const context = {navigator: {doNotTrack: '0'}, URL, URLSearchParams,
    location: {protocol: 'https:', search: '', hostname: 'agent-island.pages.dev'},
    document: {referrer: '', documentElement: {lang: 'en'}, addEventListener: (name, fn) => {listener = fn}},
    window: {SITE: {dmgUrl: '../download/Agent-Island-0.3.4.dmg'}},
    fetch: (url, options) => {requests.push(JSON.parse(options.body)); return Promise.resolve()}};
  vm.runInNewContext(browserCode, context);
  assert.equal(requests[0].event, 'page_view');
  assert.equal(requests[0].target, 'en');
  for (const [attr, target] of [['data-lang-switch', 'lang_switch'], ['data-lang-hint', 'lang_hint'], ['data-lang-hint-close', 'lang_hint_close']]) {
    listener({target: {closest: () => ({id: '', getAttribute: () => null, matches: sel => sel === `[${attr}]`})}});
    assert.equal(requests.at(-1).target, target);
  }
}

// Both publish paths must ship the English page and its share card.
for (const script of ['publish_site.sh', 'publish_site_analytics.mjs']) {
  const src = fs.readFileSync(new URL(script, import.meta.url), 'utf8');
  assert.ok(src.includes('en/index.html'), `${script} does not ship en/index.html`);
  assert.ok(src.includes('og-card-en.jpg'), `${script} does not ship og-card-en.jpg`);
  // The shell script writes the path out; the Node script builds it from a '../' prefix.
  assert.ok(src.includes('../download/') || src.includes("['en/index.html', '../']"), `${script} does not point /en/ at ../download/`);
}
console.log('Site language tests passed: page tagging, language clicks, publish lists.');

// Stats API: the recent-visits breakdown keeps country, device, source and page together.
{
  const statRows = [];
  const statEnv = { STATS_TOKEN: 't', ANALYTICS_DB: {
    prepare: sql => ({ bind: (...values) => ({ sql, values }) }),
    batch: async statements => { statRows.push(...statements); return statements.map((s, i) => ({ results: i === 12
      ? [{day: '2026-10-15', country: 'US', device: 'desktop', source: 'news.ycombinator.com', page: 'en', c: 1}] : [{c: 0}] })); }
  }};
  const res = await worker.fetch(new Request('https://agent-island.pages.dev/api/analytics/stats?token=t'), statEnv, ctx);
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.deepEqual(body.recent[0], {day: '2026-10-15', country: 'US', device: 'desktop', source: 'news.ycombinator.com', page: 'en', c: 1});
  assert.match(statRows[12].sql, /GROUP BY day, country, device, source, target/);
  assert.equal((await worker.fetch(new Request('https://agent-island.pages.dev/api/analytics/stats?token=wrong'), statEnv, ctx)).status, 401);
}
console.log('Site stats tests passed: recent-visits breakdown, token check.');

// GitHub Pages mirror: worker accepts CORS reports from https://bill-fei.github.io and frontend sends there.
{
  const ghHeaders = {'Origin': 'https://bill-fei.github.io', 'Sec-Fetch-Site': 'cross-site', 'Content-Type': 'text/plain'};
  const optRes = await worker.fetch(req(null, {'Origin': 'https://bill-fei.github.io'}, '/api/analytics', 'OPTIONS'), env, ctx);
  assert.equal(optRes.status, 204);
  assert.equal(optRes.headers.get('Access-Control-Allow-Origin'), 'https://bill-fei.github.io');

  assert.equal((await worker.fetch(req(null, {'Origin': 'https://evil.example'}, '/api/analytics', 'OPTIONS'), env, ctx)).status, 403);
  assert.equal((await worker.fetch(req({event: 'download_request', source: 'direct', test: true}), env, ctx)).status, 400);

  for (const body of [
    {event: 'page_view', target: '', source: 'bill-portfolio', test: true},
    {event: 'click', target: 'download_hero', source: 'bill-portfolio', test: true},
    {event: 'visible_time', bucket: '10_29s', source: 'bill-portfolio', test: true},
    {event: 'download_request', target: 'installer', source: 'bill-portfolio', test: true}
  ]) {
    const res = await worker.fetch(req(body, ghHeaders), env, ctx);
    assert.equal(res.status, 204);
    assert.equal(res.headers.get('Access-Control-Allow-Origin'), 'https://bill-fei.github.io');
  }
  assert.equal(rows.at(-1)[1], 'download_request');
  assert.equal(rows.at(-1)[2], 'installer');
  assert.equal(rows.at(-1)[5], 'bill-portfolio');

  let sent = [], listener;
  const context = {navigator: {doNotTrack: '0'}, URL, URLSearchParams,
    location: {protocol: 'https:', origin: 'https://bill-fei.github.io', search: '?analytics_test=1', hostname: 'bill-fei.github.io'},
    document: {referrer: 'https://bill-fei.github.io/bill-portfolio/', documentElement: {lang: 'zh-CN'}, addEventListener: (name, fn) => {listener = fn}},
    window: {SITE: {dmgUrl: 'download/Agent-Island-0.3.12.dmg'}},
    fetch: (url, options) => {sent.push({url, headers: options.headers, body: JSON.parse(options.body)}); return Promise.resolve()}};
  vm.runInNewContext(browserCode, context);
  assert.equal(sent.length, 1);
  assert.equal(sent[0].url, 'https://agent-island.pages.dev/api/analytics');
  assert.equal(sent[0].headers['Content-Type'], 'text/plain');
  assert.equal(sent[0].body.event, 'page_view');
  assert.equal(sent[0].body.source, 'bill-portfolio');

  listener({target: {closest: () => ({id: 'dmgLink', getAttribute: () => null, classList: {contains: () => false}, matches: () => true})}});
  assert.equal(sent.length, 3);
  assert.equal(sent[1].body.event, 'click');
  assert.equal(sent[1].body.target, 'download_section');
  assert.equal(sent[2].body.event, 'download_request');
  assert.equal(sent[2].body.target, 'installer');
}
console.log('GitHub Pages cross-origin analytics tests passed.');
