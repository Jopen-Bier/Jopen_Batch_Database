// ============================================================================
// products-tab.js — the "Products & EAN" tab of Packaged goods
// (packaging.html#products): products (the beer as sold) with client,
// best-before months per package, EAN per packaging article (check digit
// checked) and the recipes they are the default product for. Module
// "products" (planning). Calculations come from products.js.
//
// Browser only: <script src="pallet-labels.js"></script><script src="products.js"></script>
// <script src="batch-report-shell.js"></script><script src="products-tab.js"></script>,
// then initProductsTab({ canEdit, canDelete }). Uses the pd-* elements of the tab.
// ============================================================================
(function () {
  const FORMAT_LABELS = { bottle: 'Bottle', can: 'Can', keg: 'Keg', tank: 'Tank' };
  const page = {
    canEdit: false, canDelete: false,
    products: [], eans: [], defaults: [], breweries: [], articles: [], groups: new Map(),
  };
  const view = { q: '', client: '', status: 'active', problems: false };

  function showMessage(text, isError) {
    const el = document.getElementById('pd-message');
    el.textContent = text;
    el.className = 'br-message' + (isError ? ' error' : '');
    el.style.display = text ? '' : 'none';
  }

  // ------------------------------------------------------------ loading
  async function loadAll() {
    const res = await Promise.all([
      fetchAllRows(supabaseClient.from('products').select('*').order('name').order('id')),
      fetchAllRows(supabaseClient.from('product_articles').select('id, product_id, article_id, ean').order('id')),
      supabaseClient.from('recipe_default_products').select('recipe_group_id, product_id').order('recipe_group_id'),   // one row per recipe group: well below the 1000-row page
      supabaseClient.from('breweries').select('id, name, is_active').order('sort_order').order('name'),
      supabaseClient.from('packaging_articles').select('id, code, name, package_format, liters_per_unit, is_active, sort_order').order('sort_order').order('id'),
      fetchAllRows(supabaseClient.from('recipes').select('id, name, recipe_group_id, version_major, version_minor').order('id')),
    ]);
    const failed = res.find((r) => r.error);
    if (failed) throw failed.error;
    const [products, eans, defaults, breweries, articles, recipes] = res.map((r) => r.data);
    // One entry per recipe group (all versions): the name of the latest version.
    const groups = new Map();
    recipes.filter((r) => r.recipe_group_id).forEach((r) => {
      const g = groups.get(r.recipe_group_id);
      const newer = !g || (r.version_major || 0) > g.major || ((r.version_major || 0) === g.major && (r.version_minor || 0) >= g.minor);
      if (newer) groups.set(r.recipe_group_id, { id: r.recipe_group_id, name: r.name, major: r.version_major || 0, minor: r.version_minor || 0 });
    });
    Object.assign(page, { products, eans, defaults, breweries, articles, groups });
  }

  const breweryName = (id) => (page.breweries.find((b) => b.id === id) || {}).name || '';
  const articleById = (id) => page.articles.find((a) => a.id === id) || null;
  const eansOf = (p) => page.eans.filter((e) => e.product_id === p.id);
  const groupsOf = (p) => page.defaults.filter((d) => d.product_id === p.id).map((d) => page.groups.get(d.recipe_group_id) || { id: d.recipe_group_id, name: '(recipe not found)' });

  // What to check on a product: EAN problems, shared EANs, EAN without best before.
  function problemsOf(p) {
    const out = [];
    eansOf(p).forEach((e) => {
      const a = articleById(e.article_id);
      const pr = eanProblem(e.ean);
      if (pr.level) out.push(`${a ? a.name : 'Article'}: ${pr.text}`);
      const others = page.eans.filter((x) => x.ean === e.ean && x.product_id !== p.id).map((x) => (page.products.find((q) => q.id === x.product_id) || {}).name);
      if (others.length) out.push(`${a ? a.name : 'Article'}: EAN also on ${[...new Set(others)].join(', ')}`);
    });
    const formats = new Set(eansOf(p).map((e) => (articleById(e.article_id) || {}).package_format).filter(Boolean));
    formats.forEach((f) => { if (!bestBeforeMonths(p, f)) out.push(`EAN for ${f} but no ${f} best before`); });
    if (p.is_active && !eansOf(p).length) out.push('No EAN yet');
    return [...new Set(out)];
  }

  // ------------------------------------------------------------ list
  function visibleProducts() {
    const q = view.q.trim().toLowerCase();
    return page.products.filter((p) => (!view.status || (view.status === 'active') === p.is_active)
      && (!view.client || String(p.brewery_id) === view.client)
      && (!q || p.name.toLowerCase().includes(q) || eansOf(p).some((e) => e.ean.includes(q)) || groupsOf(p).some((g) => g.name.toLowerCase().includes(q)))
      && (!view.problems || problemsOf(p).length));
  }

  function renderList() {
    const list = visibleProducts();
    const months = (v) => (v ? `${v}` : '<span class="br-note">—</span>');
    const rows = list.map((p) => {
      const probs = problemsOf(p);
      const n = new Set(eansOf(p).map((e) => e.ean)).size;
      return `<tr class="${p.is_active ? '' : 'archived'}" data-product="${p.id}" tabindex="0">
        <td><b>${escapeHtml(p.name)}</b>${probs.length ? ` <span class="pd-flag" title="${escapeHtml(probs.join('\n'))}">⚠ ${probs.length}</span>` : ''}${p.is_active ? '' : ' <span class="br-note">· archived</span>'}</td>
        <td>${escapeHtml(breweryName(p.brewery_id))}</td>
        <td class="n">${months(p.best_before_bottle_months)}</td><td class="n">${months(p.best_before_can_months)}</td><td class="n">${months(p.best_before_keg_months)}</td>
        <td class="n">${n || '<span class="br-note">0</span>'}</td>
        <td class="recipes pd-hide-sm">${escapeHtml(groupsOf(p).map((g) => g.name).join(', '))}</td></tr>`;
    }).join('');
    document.getElementById('pd-list').innerHTML = `
      <div class="br-note" style="margin-bottom:6px;">${list.length} of ${page.products.length} products · best before in months · click a product to ${page.canEdit ? 'edit' : 'see'} it</div>
      <div class="br-table-wrap"><table class="br-ing pd-table">
        <thead><tr><th>Product</th><th>Client</th><th class="n">Bottle</th><th class="n">Can</th><th class="n">Keg</th><th class="n">EANs</th><th class="pd-hide-sm">Default for recipes</th></tr></thead>
        <tbody>${rows || '<tr><td colspan="7" class="small">No products match.</td></tr>'}</tbody></table></div>`;
  }

  function renderFilters() {
    const used = new Set(page.products.map((p) => p.brewery_id));
    document.getElementById('pd-client').innerHTML = '<option value="">All clients</option>'
      + page.breweries.filter((b) => used.has(b.id)).map((b) => `<option value="${b.id}"${String(b.id) === view.client ? ' selected' : ''}>${escapeHtml(b.name)}</option>`).join('');
  }

  // ------------------------------------------------------------ editor
  function openEditor(product) {
    document.getElementById('pd-dialog')?.remove();
    const ro = !page.canEdit;
    const p = product || { id: null, name: '', brewery_id: (page.breweries.find((b) => b.name === 'Jopen') || {}).id || null, best_before_bottle_months: null, best_before_can_months: null, best_before_keg_months: null, is_active: true, comment: '' };
    // Working copy: EAN per article id, recipe groups.
    const state = {
      name: p.name, brewery_id: p.brewery_id, bottle: p.best_before_bottle_months, can: p.best_before_can_months, keg: p.best_before_keg_months,
      is_active: p.is_active, comment: p.comment || '',
      eans: new Map((p.id ? eansOf(p) : []).map((e) => [e.article_id, e.ean])),
      groups: (p.id ? groupsOf(p) : []).map((g) => g.id),
      error: '',
    };
    const overlay = document.createElement('div');
    overlay.className = 'br-dialog-overlay';
    overlay.id = 'pd-dialog';
    const dis = ro ? ' disabled' : '';
    const otherOwner = (groupId) => {
      const d = page.defaults.find((x) => x.recipe_group_id === groupId && x.product_id !== p.id);
      return d ? (page.products.find((x) => x.id === d.product_id) || {}).name : null;
    };
    // Problem of a typed EAN plus other products that already have it.
    const eanMessage = (v) => {
      const pr = eanProblem(v);
      const shared = v ? page.eans.filter((x) => x.ean === v && x.product_id !== p.id).map((x) => (page.products.find((q) => q.id === x.product_id) || {}).name) : [];
      return { level: pr.level, text: [pr.text, shared.length ? `Also on ${[...new Set(shared)].join(', ')}` : ''].filter(Boolean).join(' · ') };
    };
    // Updated in place while typing: a re-render would swallow a click on Save.
    const showEanMessage = (el) => {
      const m = eanMessage(el.value.replace(/\s/g, ''));
      el.classList.toggle('bad', m.level === 'error');
      const msg = overlay.querySelector(`#pd-ean-msg-${el.dataset.ean}`);
      msg.textContent = m.text;
      msg.className = `msg ${m.level === 'error' ? 'pd-flag' : 'pd-warn'}`;
      msg.hidden = !m.text;
    };
    const render = () => {
      const byFormat = ['bottle', 'can', 'keg', 'tank'].map((f) => ({ f, list: page.articles.filter((a) => a.package_format === f && (a.is_active !== false || state.eans.has(a.id))) })).filter((x) => x.list.length);
      const eanRows = byFormat.map(({ f, list }) => `<h4>${FORMAT_LABELS[f]}</h4>` + list.map((a) => {
        const v = state.eans.get(a.id) || '';
        const m = eanMessage(v);
        return `<label for="pd-ean-${a.id}">${escapeHtml(a.name)}</label>
          <input class="br-input${m.level === 'error' ? ' bad' : ''}" id="pd-ean-${a.id}" data-ean="${a.id}" inputmode="numeric" value="${escapeHtml(v)}"${dis}>
          <div class="msg ${m.level === 'error' ? 'pd-flag' : 'pd-warn'}" id="pd-ean-msg-${a.id}"${m.text ? '' : ' hidden'}>${escapeHtml(m.text)}</div>`;
      }).join('')).join('');
      const free = [...page.groups.values()].filter((g) => !state.groups.includes(g.id)).sort((a, b) => a.name.localeCompare(b.name));
      const breweries = page.breweries.filter((b) => b.is_active !== false || b.id === state.brewery_id);
      const num = (id, label, v) => `<div class="br-field"><label class="br-label" for="${id}">${label}</label><input class="br-input" id="${id}" inputmode="numeric" value="${v ?? ''}" placeholder="months"${dis}></div>`;
      overlay.innerHTML = `<div class="br-dialog pd-dialog" role="dialog" aria-modal="true" aria-labelledby="pd-title">
        <div class="br-dialog-title" id="pd-title">${p.id ? escapeHtml(p.name) : 'New product'}</div>
        <div class="pd-grid">
          <div class="br-field wide"><label class="br-label" for="pd-name">Name <span class="br-note">· as it is sold and printed on the pallet label</span></label><input class="br-input" id="pd-name" value="${escapeHtml(state.name)}"${dis}></div>
          <div class="br-field"><label class="br-label" for="pd-brewery">Client</label><select class="br-input" id="pd-brewery"${dis}>
            <option value="">Choose client</option>${breweries.map((b) => `<option value="${b.id}"${b.id === state.brewery_id ? ' selected' : ''}>${escapeHtml(b.name)}</option>`).join('')}</select></div>
          <div class="br-field"><span class="br-label">Status</span><label class="br-check"><input type="checkbox" id="pd-active"${state.is_active ? ' checked' : ''}${dis}> <span>Active <span class="br-note">(off = archived)</span></span></label></div>
        </div>
        <div class="pd-section">
          <div class="br-label">Best before, in months after the filling date</div>
          <div class="pd-grid">${num('pd-bottle', 'Bottle', state.bottle)}${num('pd-can', 'Can', state.can)}${num('pd-keg', 'Keg and tank', state.keg)}</div>
          <div class="br-note">18 = 1.5 years · 240 = 20 years (barrel aged)</div>
        </div>
        <div class="pd-section">
          <div class="br-label">Default product for recipes <span class="br-note">· for every version of these recipes; the Filling overview uses this name</span></div>
          <div class="pd-chips" style="margin:6px 0;">${state.groups.map((id) => `<span class="pd-chip">${escapeHtml((page.groups.get(id) || {}).name || '(recipe not found)')}${ro ? '' : `<button type="button" data-remove-group="${id}" aria-label="Remove">×</button>`}</span>`).join('') || '<span class="br-note">None yet.</span>'}</div>
          ${ro ? '' : `<select class="br-input" id="pd-add-group" style="max-width:360px;"><option value="">+ Add recipe</option>
            ${free.map((g) => { const o = otherOwner(g.id); return `<option value="${escapeHtml(g.id)}">${escapeHtml(g.name)}${o ? ` (now: ${escapeHtml(o)})` : ''}</option>`; }).join('')}</select>`}
        </div>
        <div class="pd-section">
          <div class="br-label">EAN per article <span class="br-note">· a labelled and a printed can usually share the EAN</span></div>
          <div class="pd-eans">${eanRows}</div>
        </div>
        <div class="br-field pd-section"><label class="br-label" for="pd-comment">Comment</label><input class="br-input" id="pd-comment" value="${escapeHtml(state.comment)}"${dis}></div>
        ${state.error ? `<div class="br-message error">${escapeHtml(state.error)}</div>` : ''}
        <div class="br-dialog-buttons">
          ${p.id && page.canDelete ? '<button type="button" class="br-ghost" id="pd-delete" style="margin-right:auto;">Delete</button>' : ''}
          <button type="button" class="br-ghost" id="pd-close">${ro ? 'Close' : 'Cancel'}</button>
          ${ro ? '' : '<button type="button" class="br-primary" id="pd-save">Save</button>'}
        </div></div>`;
    };
    const read = () => {
      const q = (id) => overlay.querySelector('#' + id);
      if (!q('pd-name')) return;
      state.name = q('pd-name').value;
      state.brewery_id = q('pd-brewery').value ? Number(q('pd-brewery').value) : null;
      state.is_active = q('pd-active').checked;
      ['bottle', 'can', 'keg'].forEach((f) => { state[f] = q('pd-' + f).value.trim(); });
      state.comment = q('pd-comment').value;
      overlay.querySelectorAll('input[data-ean]').forEach((el) => {
        const v = el.value.replace(/\s/g, '');
        if (v) state.eans.set(Number(el.dataset.ean), v); else state.eans.delete(Number(el.dataset.ean));
      });
    };
    const close = () => { overlay.remove(); document.removeEventListener('keydown', onKey); };
    const onKey = (e) => { if (e.key === 'Escape') close(); };
    overlay.addEventListener('click', async (e) => {
      if (e.target === overlay || e.target.closest('#pd-close')) return close();
      const rm = e.target.closest('button[data-remove-group]');
      if (rm) { read(); state.groups = state.groups.filter((g) => g !== rm.dataset.removeGroup); return render(); }
      if (e.target.closest('#pd-save')) {
        read();
        state.error = '';
        const err = await saveProduct(p, state);
        if (err) { state.error = err; return render(); }
        close();
        renderAll();
      }
      if (e.target.closest('#pd-delete')) {
        const ok = await confirmDialog({ title: `Delete ${p.name}?`, text: 'Only possible when no filling session uses it. Archive it instead to keep it for history.' });
        if (!ok) return;
        const { error } = await supabaseClient.from('products').delete().eq('id', p.id).select('id').single();
        if (error) { state.error = /foreign key/i.test(error.message) ? 'Filling sessions use this product: archive it instead.' : error.message; return render(); }
        page.products = page.products.filter((x) => x.id !== p.id);
        page.eans = page.eans.filter((x) => x.product_id !== p.id);
        page.defaults = page.defaults.filter((x) => x.product_id !== p.id);
        close();
        renderAll();
      }
    });
    overlay.addEventListener('change', (e) => {
      if (e.target.id === 'pd-add-group' && e.target.value) { read(); state.groups.push(e.target.value); return render(); }
    });
    overlay.addEventListener('input', (e) => { if (e.target.dataset.ean) showEanMessage(e.target); });
    render();
    document.addEventListener('keydown', onKey);
    document.body.appendChild(overlay);
    overlay.querySelector('#pd-name')?.focus();
  }

  // Saves product, EANs and recipe defaults; returns an error text or ''.
  async function saveProduct(p, state) {
    const name = state.name.trim();
    if (!name) return 'Fill in the name.';
    if (!state.brewery_id) return 'Choose the client.';
    const dup = page.products.find((x) => x.id !== p.id && x.name.trim().toLowerCase() === name.toLowerCase());
    if (dup) return `There is already a product "${dup.name}"${dup.is_active ? '' : ' (archived)'}.`;
    const months = {};
    for (const f of ['bottle', 'can', 'keg']) {
      const v = state[f] === null || state[f] === undefined || state[f] === '' ? null : Number(String(state[f]).replace(',', '.'));
      if (v !== null && !(Number.isInteger(v) && v > 0)) return `Best before ${f}: whole months above 0.`;
      months[`best_before_${f}_months`] = v;
    }
    for (const [articleId, ean] of state.eans) {
      if (eanProblem(ean).level === 'error') return `${(articleById(articleId) || {}).name}: ${eanProblem(ean).text}`;
    }
    const userId = (await getCurrentUser() || {}).id || null;
    const values = { name, brewery_id: state.brewery_id, is_active: state.is_active, comment: state.comment.trim() || null, ...months };
    let saved;
    if (p.id) {
      const { data, error } = await supabaseClient.from('products').update({ ...values, updated_by: userId }).eq('id', p.id).select('*').single();
      if (error) return error.message;
      saved = data;
      page.products[page.products.findIndex((x) => x.id === p.id)] = saved;
    } else {
      const { data, error } = await supabaseClient.from('products').insert(values).select('*').single();
      if (error) return error.message;
      saved = data;
      page.products.push(saved);
      page.products.sort((a, b) => a.name.localeCompare(b.name));
    }
    // EANs: update changed, insert new, delete cleared.
    const old = page.eans.filter((e) => e.product_id === saved.id);
    for (const e of old) {
      const next = state.eans.get(e.article_id);
      if (!next) {
        const { error } = await supabaseClient.from('product_articles').delete().eq('id', e.id);
        if (error) return error.message;
        page.eans = page.eans.filter((x) => x.id !== e.id);
      } else if (next !== e.ean) {
        const { error } = await supabaseClient.from('product_articles').update({ ean: next, updated_by: userId }).eq('id', e.id);
        if (error) return error.message;
        e.ean = next;
      }
    }
    const add = [...state.eans].filter(([articleId]) => !old.some((e) => e.article_id === articleId))
      .map(([article_id, ean]) => ({ product_id: saved.id, article_id, ean }));
    if (add.length) {
      const { data, error } = await supabaseClient.from('product_articles').insert(add).select('id, product_id, article_id, ean');
      if (error) return error.message;
      page.eans = page.eans.concat(data);
    }
    // Recipe defaults: one row per recipe group, so a moved recipe is re-pointed.
    const mine = page.defaults.filter((d) => d.product_id === saved.id).map((d) => d.recipe_group_id);
    const removed = mine.filter((g) => !state.groups.includes(g));
    const added = state.groups.filter((g) => !mine.includes(g));
    if (removed.length) {
      const { error } = await supabaseClient.from('recipe_default_products').delete().in('recipe_group_id', removed).eq('product_id', saved.id);
      if (error) return error.message;
      page.defaults = page.defaults.filter((d) => !removed.includes(d.recipe_group_id));
    }
    if (added.length) {
      const { error } = await supabaseClient.from('recipe_default_products')
        .upsert(added.map((g) => ({ recipe_group_id: g, product_id: saved.id, updated_by: userId })), { onConflict: 'recipe_group_id' });
      if (error) return error.message;
      page.defaults = page.defaults.filter((d) => !added.includes(d.recipe_group_id)).concat(added.map((g) => ({ recipe_group_id: g, product_id: saved.id })));
    }
    return '';
  }

  // ------------------------------------------------------------ events
  function renderAll() {
    renderFilters();
    renderList();
    const count = document.getElementById('pk-count-products');
    if (count) count.textContent = `(${page.products.filter((p) => p.is_active).length})`;
  }

  function bindEvents() {
    document.getElementById('pd-search').addEventListener('input', (e) => { view.q = e.target.value; renderList(); });
    document.getElementById('pd-client').addEventListener('change', (e) => { view.client = e.target.value; renderList(); });
    document.getElementById('pd-problems').addEventListener('change', (e) => { view.problems = e.target.checked; renderList(); });
    document.getElementById('pd-status').addEventListener('click', (e) => {
      const b = e.target.closest('button[data-status]');
      if (!b) return;
      view.status = b.dataset.status;
      document.querySelectorAll('#pd-status button').forEach((x) => x.classList.toggle('on', x === b));
      renderList();
    });
    document.getElementById('pd-new').addEventListener('click', () => openEditor(null));
    const list = document.getElementById('pd-list');
    const open = (e) => {
      const tr = e.target.closest('tr[data-product]');
      if (tr) openEditor(page.products.find((p) => p.id === Number(tr.dataset.product)));
    };
    list.addEventListener('click', open);
    list.addEventListener('keydown', (e) => { if (e.key === 'Enter') open(e); });
  }

  /** Loads and shows the tab; rights = { canEdit, canDelete } for module "products". */
  async function initProductsTab(rights) {
    page.canEdit = !!rights.canEdit;
    page.canDelete = !!rights.canDelete;
    try {
      await loadAll();
    } catch (err) {
      showMessage('Could not load the products: ' + (err.message || err), true);
      return;
    }
    showMessage('');
    document.getElementById('pd-list').style.display = '';
    if (page.canEdit) document.getElementById('pd-new').style.display = '';
    bindEvents();
    renderAll();
  }

  window.initProductsTab = initProductsTab;
})();
