// node tests/edit-lock.test.js
const assert = require('assert');
const { createEditLock, loadEditLocks, editLockTitle, editLockTimeLabel, EDIT_LOCK_RENEW_MS } = require('../edit-lock.js');

// Fake Supabase client: scripted rpc answers, records calls.
function fakeClient(answers) {
  const calls = [];
  return {
    calls,
    rpc: async (name, params) => {
      calls.push([name, params]);
      const a = answers[name];
      return typeof a === 'function' ? a(params, calls) : a;
    },
  };
}
function fakeTimers() {
  const t = { fn: null, ms: null, cleared: false };
  return { t, setIntervalFn: (fn, ms) => { t.fn = fn; t.ms = ms; return 1; }, clearIntervalFn: () => { t.cleared = true; } };
}
function fakeWindow() {
  const listeners = {};
  return { listeners, addEventListener: (ev, fn) => { listeners[ev] = fn; } };
}

(async () => {
  // 1. Time label: same day -> HH:MM, other day -> "3 Dec HH:MM"
  const now = new Date(2026, 11, 4, 15, 0);
  assert.strictEqual(editLockTimeLabel(new Date(2026, 11, 4, 14, 5), now), '14:05');
  assert.strictEqual(editLockTimeLabel(new Date(2026, 11, 3, 9, 30), now), '3 Dec 09:30');
  assert.strictEqual(editLockTimeLabel('not a date', now), '');

  // 2. Title text; own lock or no lock -> ''
  assert.strictEqual(editLockTitle({ holder: 'Daniel Schappert', since: new Date(2026, 11, 4, 14, 5), is_mine: false }, now),
    'Daniel Schappert is editing since 14:05');
  assert.strictEqual(editLockTitle({ holder: 'Daniel', since: now, is_mine: true }, now), '');
  assert.strictEqual(editLockTitle(undefined, now), '');

  // 3. Acquire + heartbeat + release on pagehide
  let client = fakeClient({ acquire_edit_lock: { data: { acquired: true }, error: null },
                            renew_edit_lock: { data: true, error: null }, release_edit_lock: { data: null, error: null } });
  let timers = fakeTimers(); let win = fakeWindow();
  let lock = createEditLock(client, 'recipe', 'g-1', { ...timers, win });
  const res = await lock.acquire();
  assert.deepStrictEqual(res, { acquired: true });
  assert.deepStrictEqual(client.calls[0], ['acquire_edit_lock', { p_type: 'recipe', p_key: 'g-1', p_take_over: false }]);
  lock.startHeartbeat();
  assert.strictEqual(timers.t.ms, EDIT_LOCK_RENEW_MS);
  assert.strictEqual(await timers.t.fn(), true);
  assert.deepStrictEqual(client.calls[1], ['renew_edit_lock', { p_type: 'recipe', p_key: 'g-1' }]);
  await win.listeners.pagehide();
  assert.deepStrictEqual(client.calls[2], ['release_edit_lock', { p_type: 'recipe', p_key: 'g-1' }]);
  assert.strictEqual(timers.t.cleared, true);
  assert.strictEqual(lock.isHeld(), false);

  // 4. Held by someone else: no heartbeat-lost callback, release does nothing
  client = fakeClient({ acquire_edit_lock: { data: { acquired: false, holder: 'Lusia', since: '2026-12-04T13:00:00Z', can_take_over: false }, error: null } });
  lock = createEditLock(client, 'recipe', 'g-1', fakeTimers());
  const busy = await lock.acquire();
  assert.strictEqual(busy.acquired, false);
  assert.strictEqual(busy.holder, 'Lusia');
  await lock.release();
  assert.strictEqual(client.calls.length, 1, 'no release call for a lock we never held');

  // 5. Lock taken over: renew returns false -> onLost once, heartbeat stops
  let lostCount = 0;
  client = fakeClient({ acquire_edit_lock: { data: { acquired: true }, error: null }, renew_edit_lock: { data: false, error: null } });
  timers = fakeTimers();
  lock = createEditLock(client, 'ingredient', 'g-2', { ...timers, win: fakeWindow(), onLost: () => lostCount++ });
  await lock.acquire(); lock.startHeartbeat();
  assert.strictEqual(await lock.renew(), false);
  assert.strictEqual(lostCount, 1);
  assert.strictEqual(lock.isLost(), true);
  assert.strictEqual(timers.t.cleared, true);
  assert.strictEqual(await lock.renew(), false, 'no further renewals after losing the lock');
  assert.strictEqual(lostCount, 1);

  // 6. Network error on renew is not a lost lock
  client = fakeClient({ acquire_edit_lock: { data: { acquired: true }, error: null }, renew_edit_lock: { data: null, error: { message: 'offline' } } });
  lock = createEditLock(client, 'recipe', 'g-3', { ...fakeTimers(), win: fakeWindow(), onLost: () => { throw new Error('must not be lost'); } });
  await lock.acquire(); lock.startHeartbeat();
  assert.strictEqual(await lock.renew(), true);
  assert.strictEqual(lock.isHeld(), true);

  // 7. Take over passes the flag; acquire error is reported, not thrown
  client = fakeClient({ acquire_edit_lock: (p) => p.p_take_over ? { data: { acquired: true, took_over_from: 'Daniel' }, error: null } : { data: null, error: { message: 'boom' } } });
  lock = createEditLock(client, 'recipe', 'g-4', fakeTimers());
  assert.deepStrictEqual(await lock.acquire(), { acquired: false, error: 'boom' });
  assert.deepStrictEqual(await lock.acquire(true), { acquired: true, took_over_from: 'Daniel' });

  // 8. loadEditLocks: map by key; error -> empty map
  client = fakeClient({ list_edit_locks: { data: [{ entity_key: 'g-1', holder: 'Daniel', since: 'x', is_mine: false }], error: null } });
  const m = await loadEditLocks(client, 'recipe');
  assert.deepStrictEqual(m.get('g-1'), { holder: 'Daniel', since: 'x', is_mine: false });
  assert.deepStrictEqual(client.calls[0], ['list_edit_locks', { p_type: 'recipe' }]);
  client = fakeClient({ list_edit_locks: { data: null, error: { message: 'no' } } });
  assert.strictEqual((await loadEditLocks(client, 'recipe')).size, 0);

  // 9. Leaving the page: release goes out as a keepalive fetch with the session token
  const fetches = [];
  client = fakeClient({ acquire_edit_lock: { data: { acquired: true }, error: null },
                        renew_edit_lock: { data: true, error: null }, release_edit_lock: { data: null, error: null } });
  let token = 'tok-1';
  client.auth = { getSession: async () => ({ data: { session: { access_token: token } } }) };
  win = fakeWindow(); timers = fakeTimers();
  lock = createEditLock(client, 'recipe', 'g-5', { ...timers, win,
    api: { url: 'https://x.supabase.co', key: 'pub-key' },
    fetchFn: (url, init) => { fetches.push([url, init]); return Promise.resolve({ ok: true }); } });
  await lock.acquire(); lock.startHeartbeat();
  token = 'tok-2';                       // refreshed session: picked up at the next renewal
  await timers.t.fn();
  await win.listeners.pagehide();
  assert.strictEqual(fetches.length, 1);
  assert.strictEqual(fetches[0][0], 'https://x.supabase.co/rest/v1/rpc/release_edit_lock');
  assert.strictEqual(fetches[0][1].keepalive, true);
  assert.strictEqual(fetches[0][1].method, 'POST');
  assert.strictEqual(fetches[0][1].headers.apikey, 'pub-key');
  assert.strictEqual(fetches[0][1].headers.Authorization, 'Bearer tok-2');
  assert.deepStrictEqual(JSON.parse(fetches[0][1].body), { p_type: 'recipe', p_key: 'g-5' });
  assert.ok(!client.calls.some((c) => c[0] === 'release_edit_lock'), 'no cancelled normal request as well');
  assert.strictEqual(lock.isHeld(), false);
  assert.strictEqual(timers.t.cleared, true);
  await win.listeners.pagehide();         // a second pagehide sends nothing
  assert.strictEqual(fetches.length, 1);

  // 10. keepForReload: the page reopens itself, so leaving does not release
  fetches.length = 0;
  client = fakeClient({ acquire_edit_lock: { data: { acquired: true }, error: null }, release_edit_lock: { data: null, error: null } });
  client.auth = { getSession: async () => ({ data: { session: { access_token: 't' } } }) };
  win = fakeWindow();
  lock = createEditLock(client, 'recipe', 'g-6', { ...fakeTimers(), win, api: { url: 'https://x', key: 'k' },
    fetchFn: (u, i) => { fetches.push([u, i]); return Promise.resolve(); } });
  await lock.acquire(); lock.startHeartbeat();
  lock.keepForReload();
  await win.listeners.pagehide();
  assert.strictEqual(fetches.length, 0);
  assert.ok(!client.calls.some((c) => c[0] === 'release_edit_lock'));
  // ...and a new acquire on the same object clears the flag again
  await lock.acquire(); lock.startHeartbeat();
  await win.listeners.pagehide();
  assert.strictEqual(fetches.length, 1);

  // 11. No session token known: falls back to the normal release request
  client = fakeClient({ acquire_edit_lock: { data: { acquired: true }, error: null }, release_edit_lock: { data: null, error: null } });
  client.auth = { getSession: async () => ({ data: { session: null } }) };
  win = fakeWindow(); fetches.length = 0;
  lock = createEditLock(client, 'recipe', 'g-7', { ...fakeTimers(), win, api: { url: 'https://x', key: 'k' },
    fetchFn: (u, i) => { fetches.push([u, i]); return Promise.resolve(); } });
  await lock.acquire(); lock.startHeartbeat();
  await win.listeners.pagehide();
  assert.strictEqual(fetches.length, 0);
  assert.deepStrictEqual(client.calls[client.calls.length - 1], ['release_edit_lock', { p_type: 'recipe', p_key: 'g-7' }]);

  // 12. A fetch that throws synchronously still releases via the normal request
  client = fakeClient({ acquire_edit_lock: { data: { acquired: true }, error: null }, release_edit_lock: { data: null, error: null } });
  client.auth = { getSession: async () => ({ data: { session: { access_token: 't' } } }) };
  win = fakeWindow();
  lock = createEditLock(client, 'recipe', 'g-8', { ...fakeTimers(), win, api: { url: 'https://x', key: 'k' },
    fetchFn: () => { throw new Error('keepalive not supported'); } });
  await lock.acquire(); lock.startHeartbeat();
  await win.listeners.pagehide();
  assert.deepStrictEqual(client.calls[client.calls.length - 1], ['release_edit_lock', { p_type: 'recipe', p_key: 'g-8' }]);
  assert.strictEqual(lock.isHeld(), false);

  console.log('edit-lock tests passed');
})().catch((e) => { console.error(e); process.exit(1); });
