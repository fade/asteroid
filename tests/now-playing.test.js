// SPDX-License-Identifier: AGPL-3.0-or-later
'use strict';

const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const os = require('node:os');
const vm = require('node:vm');
const { test } = require('node:test');

// Use emitted application output, never handwritten replacement JavaScript.
// HTML captures come from the partial API with recorded Icecast 2.4.4 responses.
// After loading asteroid-tests, generate assets with
// (asteroid-tests::write-now-playing-test-assets).
// The default directory is asteroid-now-playing under the configured temporary directory.
// ASTEROID_PARTIAL_DIR and ASTEROID_FRONT_PAGE_JS can override the generated paths.
const fixtures = process.env.ASTEROID_PARTIAL_DIR || path.join(os.tmpdir(), 'asteroid-now-playing');
const script = fs.readFileSync(process.env.ASTEROID_FRONT_PAGE_JS ||
  path.join(fixtures, 'front-page.js'), 'utf8');
const html = name => fs.readFileSync(path.join(fixtures, `${name}.html`), 'utf8');

function deferred() {
  let resolve;
  let reject;
  const promise = new Promise((yes, no) => { resolve = yes; reject = no; });
  return { promise, resolve, reject };
}

// Minimal DOM double: this tests refresh logic, not browser HTML conformance.
class Pane {
  constructor() { this.innerHTML = ''; }
  set innerHTML(value) {
    this.html = value;
    this.nodes = new Map();
    for (const match of value.matchAll(/<span\b([^>]*)>([\s\S]*?)<\/span>/g)) {
      const id = /\bid="([^"]+)"/.exec(match[1]);
      if (id) this.nodes.set(id[1], { textContent: match[2].replace(/<[^>]*>/g, '') });
    }
  }
  get innerHTML() { return this.html; }
  querySelector(selector) { return this.nodes.get(selector.slice(1)) || null; }
}

function harness() {
  const pane = new Pane();
  pane.innerHTML = html('multi-mount');
  const requests = [];
  const timers = new Map();
  const intervals = [];
  const events = new Map();
  const controls = {
    'stream-channel': { value: 'curated', addEventListener() {} },
    'stream-quality': { value: 'aac', addEventListener() {} },
    'stream-base-url': { value: 'http://ice.example.invalid' },
  };
  let nextTimer = 0;
  let now = 100000;
  const context = {
    AbortController, encodeURIComponent,
    Date: { now() { return now; } },
    console: { log() {}, error() {} },
    localStorage: { getItem() { return null; }, setItem() {} },
    location: { pathname: '/asteroid/', href: '' },
    navigator: {},
    setTimeout(fn, delay) {
      const id = ++nextTimer;
      timers.set(id, { fn, delay, due: now + delay });
      return id;
    },
    clearTimeout(id) { timers.delete(id); },
    setInterval(fn, delay) { intervals.push({ fn, delay }); },
    addEventListener() {},
    fetch(url, options) {
      const pending = deferred();
      requests.push({ url, options, ...pending });
      // Deliberately allow late resolution after abort to exercise race guards.
      return pending.promise;
    },
    document: {
      getElementById(id) {
        if (id === 'now-playing') return pane;
        return controls[id] || pane.nodes.get(id) || null;
      },
      querySelector() { return null; },
      createElement() { return new Pane(); },
      addEventListener(name, fn) { events.set(name, fn); },
    },
  };
  context.window = context;
  context.self = context;
  context.parent = context;
  vm.createContext(context);
  vm.runInContext(script, context);
  return {
    context, pane, requests, timers, intervals, events, controls,
    count: () => pane.querySelector('#current-listeners').textContent,
    start: () => context.updateNowPlaying(),
    advance(ms, runTimers = true) {
      now += ms;
      if (runTimers) {
        for (const [id, timer] of [...timers]) {
          if (timer.due <= now && timers.delete(id)) timer.fn();
        }
      }
    },
  };
}

function response(body, { ok = true, type = 'text/html' } = {}) {
  return { ok, headers: { get() { return type; } }, text() { return Promise.resolve(body); } };
}

test('routine refresh retains the valid count, bypasses cache, and releases its state', async () => {
  const h = harness();
  assert.equal(h.count(), '3');
  const pending = h.start();
  assert.equal(h.count(), '3');
  assert.equal(h.requests[0].options.cache, 'no-store');
  assert.match(h.requests[0].url, /mount=asteroid.aac$/);
  h.requests[0].resolve(response(html('multi-mount')));
  await pending;
  assert.equal(h.count(), '3');
  assert.equal(h.timers.size, 0);
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
});

test('a five-second tick coalesces while a healthy six-second response is pending', async () => {
  const h = harness();
  const pending = h.start();
  const request = h.context.NOWPLAYINGREQUEST;
  h.advance(5000);
  const tick = h.intervals.find(({ fn, delay }) =>
    fn === h.context.updateNowPlaying && delay === 5000);
  assert.equal(tick.fn(), pending);
  assert.equal(h.context.NOWPLAYINGREQUEST, request);
  assert.equal(h.requests.length, 1);
  assert.equal(h.requests[0].options.signal.aborted, false);
  assert.equal(h.count(), '3');
  h.advance(1000);
  h.requests[0].resolve(response(html('zero')));
  await pending;
  assert.equal(h.count(), '0');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.timers.size, 0);
});

test('zero, HTTP failure, and recovery remain distinct', async () => {
  const h = harness();
  for (const [body, ok, expected] of [
    [html('zero'), true, '0'],
    [html('mounted-zero'), true, '0'],
    [html('multi-mount'), false, 'Unavailable'],
    [html('multi-mount'), true, '3'],
    [html('unavailable'), true, 'Unavailable'],
  ]) {
    const previous = h.count();
    const pending = h.start();
    assert.equal(h.count(), previous);
    h.requests.at(-1).resolve(response(body, { ok }));
    await pending;
    assert.equal(h.count(), expected);
    assert.equal(h.context.NOWPLAYINGREQUEST, null);
    assert.equal(h.timers.size, 0);
  }
});

test('network rejection removes the last count', async () => {
  const h = harness();
  const pending = h.start();
  h.requests[0].reject(new Error('Synthetic network failure'));
  await pending;
  assert.equal(h.count(), 'Unavailable');
  assert.equal(h.timers.size, 0);
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
});

test('missing content type, JSON, and unrelated HTML cannot preserve a number', async () => {
  for (const options of [{ type: null }, { type: 'application/json' }, { type: 'text/html' }]) {
    const h = harness();
    const pending = h.start();
    h.requests[0].resolve(response('<p>Synthetic invalid partial</p>', options));
    await pending;
    assert.equal(h.count(), 'Unavailable');
    assert.equal(h.timers.size, 0);
    assert.equal(h.context.NOWPLAYINGREQUEST, null);
  }
});

test('an older response body cannot overwrite a newer result', async () => {
  const h = harness();
  const oldBody = deferred();
  const old = h.start();
  h.requests[0].resolve({ ok: true, headers: { get: () => 'text/html' }, text: () => oldBody.promise });
  await Promise.resolve();
  h.controls['stream-channel'].value = 'shuffle';
  const latest = h.start();
  assert.equal(h.requests[0].options.signal.aborted, true);
  h.requests[1].resolve(response(html('multi-mount')));
  await latest;
  oldBody.resolve(html('zero'));
  await old;
  assert.equal(h.count(), '3');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.timers.size, 0);
});

test('an older failure cannot erase a newer result', async () => {
  const h = harness();
  const old = h.start();
  h.controls['stream-channel'].value = 'shuffle';
  const latest = h.start();
  h.requests[1].resolve(response(html('multi-mount')));
  await latest;
  h.requests[0].reject(new Error('Synthetic late failure'));
  await old;
  assert.equal(h.count(), '3');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
});

test('a changed channel rejects metadata for the previous mount', async () => {
  const h = harness();
  const pending = h.start();
  h.controls['stream-channel'].value = 'shuffle';
  h.requests[0].resolve(response(html('zero')));
  await pending;
  assert.equal(h.count(), '3');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  const latest = h.start();
  assert.match(h.requests[1].url, /mount=asteroid-shuffle.mp3$/);
  h.requests[1].resolve(response(html('multi-mount')));
  await latest;
  assert.equal(h.count(), '3');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
});

test('timeout rejects late success and permits recovery', async () => {
  const h = harness();
  const pending = h.start();
  const timer = [...h.timers.values()][0];
  assert.equal(timer.delay, 8000);
  h.advance(8000);
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.count(), 'Unavailable');
  assert.equal(h.requests[0].options.signal.aborted, true);
  h.requests[0].resolve(response(html('multi-mount')));
  await pending;
  assert.equal(h.count(), 'Unavailable');
  const next = h.start();
  h.requests[1].resolve(response(html('zero')));
  await next;
  assert.equal(h.count(), '0');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
});

test('timeout releases state before a delayed abort rejection and allows recovery', async () => {
  const h = harness();
  const old = h.start();
  h.advance(8000);
  assert.equal(h.requests[0].options.signal.aborted, true);
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.count(), 'Unavailable');
  const recovery = h.start();
  const current = h.context.NOWPLAYINGREQUEST;
  assert.equal(h.requests.length, 2);
  h.requests[0].reject(new Error('Synthetic delayed abort rejection'));
  await old;
  assert.equal(h.context.NOWPLAYINGREQUEST, current);
  assert.equal(h.timers.size, 1);
  h.requests[1].resolve(response(html('multi-mount')));
  await recovery;
  assert.equal(h.count(), '3');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.timers.size, 0);
});

test('a tick after the deadline can recover even before the timeout callback runs', async () => {
  const h = harness();
  const old = h.start();
  h.advance(9000, false);
  const recovery = h.start();
  assert.equal(h.requests.length, 2);
  assert.equal(h.requests[0].options.signal.aborted, true);
  assert.equal(h.count(), 'Unavailable');
  const current = h.context.NOWPLAYINGREQUEST;
  h.requests[0].resolve(response(html('multi-mount')));
  await old;
  assert.equal(h.context.NOWPLAYINGREQUEST, current);
  assert.equal(h.timers.size, 1);
  h.requests[1].resolve(response(html('zero')));
  await recovery;
  assert.equal(h.count(), '0');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.timers.size, 0);
});

test('a response after its deadline is unavailable even when the timer is delayed', async () => {
  const h = harness();
  const pending = h.start();
  h.advance(8000, false);
  h.requests[0].resolve(response(html('multi-mount')));
  await pending;
  assert.equal(h.count(), 'Unavailable');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.timers.size, 0);
});

test('synchronous fetch failure releases its request and permits recovery', async () => {
  const h = harness();
  const fetch = h.context.fetch;
  h.context.fetch = () => { throw new Error('Synthetic synchronous fetch failure'); };
  await h.start();
  assert.equal(h.count(), 'Unavailable');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
  assert.equal(h.timers.size, 0);
  h.context.fetch = fetch;
  const recovery = h.start();
  h.requests[0].resolve(response(html('zero')));
  await recovery;
  assert.equal(h.count(), '0');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
});

test('the emitted page wires initial load and five-second polling to this refresh', async () => {
  const h = harness();
  assert.ok(h.intervals.some(({ fn, delay }) => fn === h.context.updateNowPlaying && delay === 5000));
  h.events.get('DOMContentLoaded')();
  assert.equal(h.requests.length, 1);
  assert.equal(h.count(), '3');
  h.requests[0].resolve(response(html('zero')));
  for (let i = 0; i < 8; i++) await Promise.resolve();
  assert.equal(h.count(), '0');
  assert.equal(h.context.NOWPLAYINGREQUEST, null);
});
