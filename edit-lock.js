// ============================================================================
// edit-lock.js — one person edits a recipe or ingredient at a time.
//
// Database side: table edit_locks + functions acquire_edit_lock /
// renew_edit_lock / release_edit_lock / list_edit_locks (migration
// 20261204…_edit_locks). A lock is held per recipe_group_id /
// ingredient_group_id and expires 10 minutes after the last renewal.
//
// Editor pages:
//   const lock = createEditLock(supabaseClient, 'recipe', recipe.recipe_group_id, { onLost });
//   const res = await lock.acquire();          // { acquired, holder, since, can_take_over, ... }
//   if (res.acquired) lock.startHeartbeat();   // renews every minute; onLost() when taken over
//   // released automatically when the page is left (pagehide), with a
//   // keepalive request so the browser still delivers it while the page
//   // closes (a normal request is cancelled and left the lock for 10 minutes)
//   lock.keepForReload();                      // before the page reloads itself: keep the lock
// Overview pages:
//   const locks = await loadEditLocks(supabaseClient, 'recipe');   // Map key -> { holder, since, is_mine }
//   editLockTitle(locks.get(groupId))  ->  'Daniel is editing since 14:05'
// ============================================================================

const EDIT_LOCK_RENEW_MS = 60 * 1000;

/** "14:05" (today) or "3 Dec 14:05" (another day), in the browser's time zone. */
function editLockTimeLabel(since, now = new Date()) {
  const d = since instanceof Date ? since : new Date(since);
  if (Number.isNaN(d.getTime())) return '';
  const time = d.toLocaleTimeString('en-GB', { hour: '2-digit', minute: '2-digit' });
  const sameDay = d.toDateString() === now.toDateString();
  return sameDay ? time : `${d.toLocaleDateString('en-GB', { day: 'numeric', month: 'short' })} ${time}`;
}

/** Tooltip / banner text for a lock held by someone else; '' when there is none. */
function editLockTitle(lock, now = new Date()) {
  if (!lock || lock.is_mine) return '';
  const when = editLockTimeLabel(lock.since, now);
  return `${lock.holder || 'Someone'} is editing${when ? ' since ' + when : ''}`;
}

/** Current locks of one type: Map entity_key -> { holder, since, is_mine }. Empty on error. */
async function loadEditLocks(client, type) {
  const { data, error } = await client.rpc('list_edit_locks', { p_type: type });
  const map = new Map();
  if (error || !Array.isArray(data)) return map;
  data.forEach((l) => map.set(l.entity_key, { holder: l.holder, since: l.since, is_mine: !!l.is_mine }));
  return map;
}

/** Project URL and publishable key for the keepalive release (config.js globals, else the client's own). */
function editLockApi(client) {
  const url = (typeof SUPABASE_URL !== 'undefined' && SUPABASE_URL) || (client && client.supabaseUrl) || '';
  const key = (typeof SUPABASE_ANON_KEY !== 'undefined' && SUPABASE_ANON_KEY) || (client && client.supabaseKey) || '';
  return { url: String(url).replace(/\/+$/, ''), key };
}

function createEditLock(client, type, key, { onLost, setIntervalFn, clearIntervalFn, win, fetchFn, api } = {}) {
  const si = setIntervalFn || ((fn, ms) => setInterval(fn, ms));
  const ci = clearIntervalFn || ((h) => clearInterval(h));
  const w = win || (typeof window !== 'undefined' ? window : null);
  const doFetch = fetchFn || (typeof fetch === 'function' ? fetch : null);
  let timer = null;
  let held = false;
  let lost = false;
  let keepOnLeave = false;
  let accessToken = null;   // last known session token, for the release while the page closes

  // The release on leaving must be sent synchronously, so the token is looked up beforehand.
  async function rememberToken() {
    if (!client.auth || typeof client.auth.getSession !== 'function') return;
    try {
      const { data } = await client.auth.getSession();
      accessToken = (data && data.session && data.session.access_token) || null;
    } catch (e) { /* keep the previous token */ }
  }

  async function acquire(takeOver = false) {
    const { data, error } = await client.rpc('acquire_edit_lock', { p_type: type, p_key: key, p_take_over: !!takeOver });
    if (error) return { acquired: false, error: error.message };
    held = !!(data && data.acquired);
    lost = false;
    keepOnLeave = false;
    if (held) await rememberToken();
    return data || { acquired: false };
  }

  async function renew() {
    if (!held) return false;
    const { data, error } = await client.rpc('renew_edit_lock', { p_type: type, p_key: key });
    if (error) return true;            // a network hiccup is not a lost lock; the next renewal retries
    if (data === false) {
      held = false; lost = true;
      stopHeartbeat();
      if (onLost) onLost();
      return false;
    }
    await rememberToken();   // tokens refresh about hourly; the renewal keeps ours current
    return true;
  }

  function startHeartbeat() {
    stopHeartbeat();
    timer = si(renew, EDIT_LOCK_RENEW_MS);
    if (w && w.addEventListener) w.addEventListener('pagehide', releaseOnLeave);
  }

  function stopHeartbeat() {
    if (timer !== null) { ci(timer); timer = null; }
  }

  function release() {
    stopHeartbeat();
    if (!held) return Promise.resolve();
    held = false;
    return client.rpc('release_edit_lock', { p_type: type, p_key: key });
  }

  // Page is closing or navigating away. A normal request is cancelled by the
  // browser at this point, so the release goes out as a keepalive request.
  function releaseOnLeave() {
    stopHeartbeat();
    if (!held) return Promise.resolve();
    if (keepOnLeave) return Promise.resolve();   // the page reopens itself and claims the lock again
    const { url, key: apiKey } = api || editLockApi(client);
    if (doFetch && url && apiKey && accessToken) {
      held = false;
      try {
        return Promise.resolve(doFetch(`${url}/rest/v1/rpc/release_edit_lock`, {
          method: 'POST',
          keepalive: true,
          headers: { 'Content-Type': 'application/json', apikey: apiKey, Authorization: `Bearer ${accessToken}` },
          body: JSON.stringify({ p_type: type, p_key: key }),
        })).catch(() => {});
      } catch (e) { /* fall back to the normal request below */ }
      held = true;
    }
    return release();
  }

  // Before the page reloads itself (save-and-stay, take-over): keep the lock,
  // so the release cannot arrive after the reloaded page has claimed it again.
  function keepForReload() { keepOnLeave = true; }

  return { acquire, renew, startHeartbeat, stopHeartbeat, release, releaseOnLeave, keepForReload,
           isHeld: () => held, isLost: () => lost };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { createEditLock, loadEditLocks, editLockTitle, editLockTimeLabel, EDIT_LOCK_RENEW_MS };
}
