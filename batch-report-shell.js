// ============================================================================
// batch-report-shell.js — shared frame of the batch tabs (batch-overview.html
// and the tabs of later phases): load the batch, header with stage pill and
// save status, tab bar, confirm dialog and the "deleted · Undo" toast.
// Needs: config.js, jopen-utils.js, nav.js, batch-stages.js (tabs); styles in
// batch-report.css. Spec: docs/batch-report/screens.md, "Shared behaviour".
// ============================================================================

/** Id of the batch in the page URL (?id=…), or null. */
function batchIdFromUrl() {
  const id = Number(new URLSearchParams(window.location.search).get('id'));
  return Number.isInteger(id) && id > 0 ? id : null;
}

/**
 * The batch with its recipe and stage: { batch, recipe, stage }.
 * Throws when the batch does not exist or cannot be read (RLS).
 */
async function loadBatchContext(batchId) {
  const [batchRes, stageRes] = await Promise.all([
    supabaseClient.from('batches')
      .select('*, recipes(id, name, beer_style, location, version_major, version_minor, brew_volume_hl, recipe_group_id, breweries(name))')
      .eq('id', batchId)
      .maybeSingle(),
    supabaseClient.from('batch_stages').select('*').eq('batch_id', batchId).maybeSingle(),
  ]);
  if (batchRes.error) throw batchRes.error;
  if (!batchRes.data) throw new Error(`Batch ${batchId} not found.`);
  const { recipes: recipe, ...batch } = batchRes.data;
  return { batch, recipe: recipe || {}, stage: (stageRes.data && stageRes.data.stage) || 'raw', stageRow: stageRes.data || null };
}

/**
 * Header + tab bar into `container`. Returns a save indicator with
 * .saving() / .saved() / .failed(message).
 */
function renderBatchHeader(container, ctx, activeTab) {
  const st = stageInfo(ctx.stage);
  const version = versionText(ctx.recipe.version_major, ctx.recipe.version_minor);
  const tabs = BATCH_TABS.map((t) => {
    if (t.key === activeTab) return `<span class="br-tab on" aria-current="page">${escapeHtml(t.label)}</span>`;
    if (!t.page) return `<span class="br-tab off" title="Arrives in phase ${t.phase}">${escapeHtml(t.label)}</span>`;
    return `<a class="br-tab" href="${batchTabHref(t.key, ctx.batch.id)}">${escapeHtml(t.label)}</a>`;
  }).join('');
  container.innerHTML = `
    <div class="br-crumb"><a href="index.html">Home</a> › <a href="all-batches.html">Batch reports</a> › ${escapeHtml(ctx.batch.batch_number)}</div>
    <div class="br-head">
      <div class="br-title">
        <h1>${escapeHtml(ctx.batch.batch_number)}</h1>
        <span class="br-beer">${escapeHtml(ctx.batch.name || ctx.recipe.name || '')} <span class="br-version">${escapeHtml(version)}</span></span>
        <span class="br-prev-wrap"><button type="button" class="br-ghost br-prev-btn" id="br-prev" aria-expanded="false" aria-controls="br-prev-list"
          title="Earlier batches of this beer, to see how they went">Last batches ▾</button><div class="br-prev-list" id="br-prev-list" hidden></div></span>
        ${ctx.recipe.location === 'jk' ? '<span class="br-jk">JK</span>' : ''}
        <span class="br-pill" style="background:${st.pill[0]}; color:${st.pill[1]};">${escapeHtml(st.label)}</span>
      </div>
    </div>`;
  // The tab bar goes right after the header, as a child of <main>: a sticky
  // element only sticks within its parent, and the header ends here.
  document.getElementById('br-tabbar')?.remove();
  const bar = document.createElement('div');
  bar.className = 'br-tabbar';
  bar.id = 'br-tabbar';
  bar.innerHTML = `
      <span class="br-tabbar-batch">${escapeHtml(ctx.batch.batch_number)} · ${escapeHtml(ctx.batch.name || ctx.recipe.name || '')}</span>
      <nav class="br-tabs" aria-label="Batch report tabs">${tabs}</nav>
      <span class="br-save" id="br-save-status" role="status"></span>`;
  container.after(bar);
  watchStickyTabBar(bar);
  bindPreviousBatches(container, ctx);
  const el = bar.querySelector('#br-save-status');
  let pending = 0;
  return {
    saving() { pending += 1; el.className = 'br-save'; el.textContent = 'Saving…'; },
    saved() { pending = Math.max(0, pending - 1); if (!pending) { el.className = 'br-save ok'; el.textContent = 'All changes saved'; } },
    failed(message) { pending = Math.max(0, pending - 1); el.className = 'br-save error'; el.textContent = 'Not saved: ' + message; },
  };
}

/**
 * "Last batches" next to the beer name (Jaap, 28-12): the most recent other
 * batches of the same beer (every version of the recipe, recipe_group_id),
 * newest first, each opening in a new tab, so problems of earlier batches
 * are one click away. Loaded on the first click.
 */
const PREVIOUS_BATCH_LIMIT = 10;
function bindPreviousBatches(container, ctx) {
  const btn = container.querySelector('#br-prev');
  const list = container.querySelector('#br-prev-list');
  if (!btn || !list) return;
  let loaded = false;
  const close = () => { list.hidden = true; btn.setAttribute('aria-expanded', 'false'); };
  btn.addEventListener('click', async () => {
    if (!list.hidden) return close();
    list.hidden = false;
    btn.setAttribute('aria-expanded', 'true');
    if (loaded) return;
    list.innerHTML = '<div class="br-note">Loading…</div>';
    const rows = await loadPreviousBatches(ctx);
    loaded = !rows.error;
    list.innerHTML = rows.error ? `<div class="br-note">Could not load: ${escapeHtml(rows.error.message || String(rows.error))}</div>`
      : !rows.length ? '<div class="br-note">No other batches of this beer yet.</div>'
        : `<div class="br-label">Last batches of this beer</div>${rows.map((b) => {
          const st = stageInfo(b.stage);
          return `<a class="br-prev-item" href="batch-overview.html?id=${b.id}" target="_blank" rel="noopener">
            <b>${escapeHtml(b.batch_number)}</b><span>${escapeHtml(b.version)}</span><span class="br-note">${escapeHtml(b.date || '')}</span>
            <span class="br-pill" style="background:${st.pill[0]}; color:${st.pill[1]};">${escapeHtml(st.label)}</span></a>`;
        }).join('')}`;
  });
  document.addEventListener('click', (e) => { if (!list.hidden && !e.target.closest('.br-prev-wrap')) close(); });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape' && !list.hidden) close(); });
}

async function loadPreviousBatches(ctx) {
  const groupId = ctx.recipe.recipe_group_id;
  const recipes = groupId
    ? await supabaseClient.from('recipes').select('id, version_major, version_minor').eq('recipe_group_id', groupId)
    : { data: [{ id: ctx.recipe.id || ctx.batch.recipe_id, version_major: ctx.recipe.version_major, version_minor: ctx.recipe.version_minor }], error: null };
  if (recipes.error) return Object.assign([], { error: recipes.error });
  const versionOf = new Map(recipes.data.map((r) => [r.id, versionText(r.version_major, r.version_minor)]));
  const batches = await supabaseClient.from('batches').select('id, batch_number, recipe_id')
    .in('recipe_id', [...versionOf.keys()]).neq('id', ctx.batch.id)
    .order('batch_number', { ascending: false }).limit(PREVIOUS_BATCH_LIMIT);
  if (batches.error) return Object.assign([], { error: batches.error });
  const ids = batches.data.map((b) => b.id);
  const stages = ids.length ? await supabaseClient.from('batch_stages').select('batch_id, stage, start_date').in('batch_id', ids) : { data: [] };
  const stageOf = new Map((stages.data || []).map((s) => [s.batch_id, s]));
  const dmyOf = (d) => (d ? String(d).slice(0, 10).split('-').reverse().join('-') : '');
  return batches.data.map((b) => {
    const s = stageOf.get(b.id) || {};
    return { id: b.id, batch_number: b.batch_number, version: versionOf.get(b.recipe_id) || '', stage: s.stage || 'raw', date: dmyOf(s.start_date) };
  });
}

// The tab bar sticks below the nav bar (batch-report.css); once it is stuck
// it also shows the batch number, as the big header has scrolled away.
function watchStickyTabBar(bar) {
  const update = () => {
    const navHeight = parseFloat(getComputedStyle(document.documentElement).getPropertyValue('--jopen-nav-h')) || 0;
    const stuck = getComputedStyle(bar).position === 'sticky' && bar.getBoundingClientRect().top <= navHeight + 1;
    bar.classList.toggle('stuck', stuck);
  };
  window.addEventListener('scroll', update, { passive: true });
  window.addEventListener('resize', update);
  update();
}

/** Confirm dialog; resolves true when confirmed. */
function confirmDialog({ title, text, okLabel = 'Delete' }) {
  return new Promise((resolve) => {
    const overlay = document.createElement('div');
    overlay.className = 'br-dialog-overlay';
    overlay.innerHTML = `
      <div class="br-dialog" role="alertdialog" aria-modal="true" aria-labelledby="br-dialog-title">
        <div class="br-dialog-title" id="br-dialog-title">${escapeHtml(title)}</div>
        <div class="br-dialog-text">${escapeHtml(text)}</div>
        <div class="br-dialog-buttons">
          <button type="button" class="br-ghost" data-answer="no">Cancel</button>
          <button type="button" class="br-danger" data-answer="yes">${escapeHtml(okLabel)}</button>
        </div>
      </div>`;
    const close = (answer) => { overlay.remove(); document.removeEventListener('keydown', onKey); resolve(answer); };
    const onKey = (e) => { if (e.key === 'Escape') close(false); };
    overlay.addEventListener('click', (e) => {
      const btn = e.target.closest('button[data-answer]');
      if (btn) close(btn.dataset.answer === 'yes');
      else if (e.target === overlay) close(false);
    });
    document.addEventListener('keydown', onKey);
    document.body.appendChild(overlay);
    overlay.querySelector('[data-answer="yes"]').focus();
  });
}

let _brToastTimer = null;
/** Toast "<label> removed" with Undo for 10 s; onUndo is called on Undo. */
function showUndoToast(label, onUndo) {
  document.querySelectorAll('.br-toast').forEach((t) => t.remove());
  clearTimeout(_brToastTimer);
  const toast = document.createElement('div');
  toast.className = 'br-toast';
  toast.setAttribute('role', 'status');
  toast.innerHTML = `<span>${escapeHtml(label)} removed</span>
    <button type="button" class="br-toast-undo">Undo</button>
    <button type="button" class="br-toast-close" aria-label="Dismiss">×</button>`;
  const close = () => { clearTimeout(_brToastTimer); toast.remove(); };
  toast.querySelector('.br-toast-undo').addEventListener('click', () => { close(); onUndo(); });
  toast.querySelector('.br-toast-close').addEventListener('click', close);
  document.body.appendChild(toast);
  _brToastTimer = setTimeout(close, 10000);
}

// ---------------------------------------------------------------- autosave

/**
 * Selector that finds the same control again after a re-render: its id, or
 * all its data-* attributes (e.g. [data-id="12"][data-field="quantity"]).
 */
function focusKeyOf(el) {
  if (!el || el === document.body || !el.dataset) return null;
  if (el.id) return '#' + CSS.escape(el.id);
  const attrs = Object.keys(el.dataset);
  if (!attrs.length) return null;
  return attrs.map((k) => `[data-${k.replace(/[A-Z]/g, (c) => '-' + c.toLowerCase())}="${CSS.escape(el.dataset[k])}"]`).join('');
}

/**
 * Returns renderSoon(focusSelector?): re-renders after the current event and
 * puts focus back on the control the user moved to (a change event fires
 * before focus leaves the input), or on focusSelector when given.
 */
function createRenderer(render) {
  let timer = null, wanted = null;
  return function renderSoon(focusSelector) {
    if (focusSelector) wanted = focusSelector;
    clearTimeout(timer);
    timer = setTimeout(() => {
      const key = wanted || focusKeyOf(document.activeElement);
      wanted = null;
      render();
      const target = key && document.querySelector(key);
      if (target) target.focus();
    }, 0);
  };
}

/**
 * Optimistic save of one row: patch the local `row`, re-render, write
 * `patch` (+ updated_by when the table has it) to `table`, and roll back on
 * an error. Returns true when saved.
 */
async function saveRowPatch({ table, row, patch, saveStatus, renderSoon, userId, stampUpdatedBy = true }) {
  const before = { ...row };
  Object.assign(row, patch);
  renderSoon();
  saveStatus.saving();
  const payload = stampUpdatedBy && userId ? { ...patch, updated_by: userId } : patch;
  const { error } = await supabaseClient.from(table).update(payload).eq('id', row.id).select('id').single();
  if (error) {
    Object.keys(row).forEach((k) => { if (!(k in before)) delete row[k]; });
    Object.assign(row, before);
    renderSoon();
    saveStatus.failed(error.message);
    return false;
  }
  saveStatus.saved();
  return true;
}

/** Number from an input ('2,75' → 2.75); undefined when the text is not a number, null when empty. */
function parseNumberInput(text) {
  const t = String(text ?? '').trim();
  if (t === '') return null;
  const n = Number(t.replace(',', '.'));
  return Number.isFinite(n) ? n : undefined;
}

/**
 * Time typed into a time field → 'HH:MM' (24-hour). Accepts '14:00', '14.00',
 * '14h30', '1400', '14', '9', '930' (→ 09:30). null when empty, undefined when
 * it is not a time of day (also '14:3': minutes after a separator need two digits).
 */
function parseTimeInput(text) {
  const t = String(text ?? '').trim();
  if (t === '') return null;
  let h, m;
  const sep = t.match(/^(\d{1,2})\s*[:.,h]\s*(\d{2})$/i);   // two minute digits: '14:3' is unfinished
  if (sep) { h = Number(sep[1]); m = Number(sep[2]); }
  else if (/^\d{1,4}$/.test(t)) {
    if (t.length <= 2) { h = Number(t); m = 0; }
    else { h = Number(t.slice(0, t.length - 2)); m = Number(t.slice(-2)); }
  } else return undefined;
  if (h > 23 || m > 59) return undefined;
  return `${String(h).padStart(2, '0')}:${String(m).padStart(2, '0')}`;
}

/**
 * Attributes of a time field. A text box instead of <input type="time">: the
 * browser's time box shows 12 or 24 hours after the computer's settings (a
 * page cannot force 24 hours), and it fires 'change' on the first digit, so
 * the page saved and redrew it while the time was still being typed. This
 * box is normalised to 'HH:MM' when it is left (or on Enter), then saved once.
 */
const TIME_INPUT_ATTRS = 'type="text" inputmode="numeric" autocomplete="off" placeholder="hh:mm" maxlength="5" data-time-input';

// Normalise a time field before the page's own 'change' handler sees it
// (capture phase on document runs first). Not a time: marked red, not saved.
if (typeof document !== 'undefined') {
  document.addEventListener('change', (e) => {
    const el = e.target;
    if (!el || !el.matches || !el.matches('input[data-time-input]')) return;
    const v = parseTimeInput(el.value);
    if (v === undefined) {
      el.classList.add('bad');
      el.title = 'Not a time: type e.g. 1400 or 14:00';
      e.stopImmediatePropagation();
      return;
    }
    el.classList.remove('bad');
    el.removeAttribute('title');
    el.value = v || '';
  }, true);
}

/** Value for a datetime-local input from a timestamptz (local time). */
function toDateTimeLocal(value) {
  if (!value) return '';
  const d = new Date(value);
  const pad = (n) => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

/** Initials per user id, from users.initials. */
async function loadUserInitials() {
  const { data } = await supabaseClient.from('users').select('id, name, initials, is_active').order('name');
  const users = data || [];
  return { users, initialsOf: (id) => (users.find((u) => u.id === id) || {}).initials || '' };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { batchIdFromUrl, parseNumberInput, parseTimeInput };
}
