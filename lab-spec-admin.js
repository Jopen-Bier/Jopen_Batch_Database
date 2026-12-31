// ============================================================================
// lab-spec-admin.js — Settings › Quality Assurance › Spec bible.
//
// The allowed deviation per parameter and stage (lab_spec_rules), shown like
// the Excel spec bible: one sheet per stage with its document history
// (lab_spec_versions), sections Physical-chemical / Microbiological /
// Sensory, a parameter once with its bands, and the limit columns in the
// Excel colours (TL red, CL amber, target green). Roles with edit rights on
// "settings_qa" change a rule in a dialog (pencil) and add rules and versions.
// The TARGET of a beer is not here: it comes from the recipe (recipe_specs)
// and is changed only there. Every rule change is logged in
// lab_spec_rules_history by a trigger.
// Loaded by settings.html (section "spec-bible"); needs lab.js.
// Pure helpers are exported for tests/lab-spec-admin.test.js.
// ============================================================================

const specAdmin = { stage: 'hbt', params: [], rules: [], versions: [], hist: [], canEdit: false };

// The spec bible has a Fermentation sheet on top of the four lab stages; lab
// samples have no fermentation stage, so its rules are shown, not judged.
const SPEC_STAGES = [['fermentation', 'Fermentation'], ...(typeof LAB_STAGES !== 'undefined' ? LAB_STAGES : [])];
const specStageLabel = (code) => (SPEC_STAGES.find(s => s[0] === code) || [code, code || '—'])[1];
const SPEC_SHEETS = { fermentation: 'Fermenting beer', cellar: 'Lager beer', processing: 'Processing', hbt: 'HBT', end_product: 'End product' };
const SPEC_SECTIONS = [['process', 'Process'], ['physical', 'Physical-chemical'], ['yeast', 'Yeast quality (if yeast is harvested)'],
  ['micro', 'Microbiological'], ['sensory', 'Organoleptical']];

const specNum = (text) => {
  const t = String(text ?? '').trim().replace(',', '.');
  if (t === '') return null;
  const n = Number(t);
  return Number.isFinite(n) ? n : NaN;
};
const specShow = (v) => (v === null || v === undefined ? '' : String(Number(v)));

/**
 * The five limit cells of a rule as the sheet shows them: { tlLow, clLow, target, clHigh, tlHigh }.
 * "±" rules: distances from the target with a sign (−0.2 / +0.2), the target "recipe" or a fixed value.
 * "value" rules: the limits themselves; the target only when fixed.
 */
function specLimitCells(rule, param) {
  const dev = rule.limit_mode === 'deviation';
  const cell = (v, sign) => (v === null || v === undefined ? '' : dev ? `${sign}${specShow(v)}` : specShow(v));
  let target = '';
  if (rule.target_value !== null && rule.target_value !== undefined) target = specShow(rule.target_value);
  else if (dev && param && param.recipe_target) target = 'recipe';
  else if (dev) target = 'set point';   // e.g. fermentation temperature: ± from the tank's set point
  if (target && Number(rule.target_offset)) target += ` + ${specShow(rule.target_offset)}`;
  return { tlLow: cell(rule.tl_low, '−'), clLow: cell(rule.cl_low, '−'), target, clHigh: cell(rule.cl_high, '+'), tlHigh: cell(rule.tl_high, '+') };
}

/**
 * The rules of one stage, ordered as the sheet: sections (physical, micro,
 * sensory, other), parameters by sort order, bands from low to high.
 * Returns [{ key, label, params: [{ param, rules }] }] (empty sections left out).
 */
function specSheet(rules, params, stage) {
  const byId = new Map(params.map(p => [p.id, p]));
  const lowOf = (r) => (r.band_from === null || r.band_from === undefined ? -Infinity : Number(r.band_from));
  const own = rules.filter(r => r.stage === stage && byId.has(r.parameter_id))
    .sort((a, b) => (byId.get(a.parameter_id).sort_order - byId.get(b.parameter_id).sort_order) || a.parameter_id - b.parameter_id
      || lowOf(a) - lowOf(b) || (a.beer_group || 0) - (b.beer_group || 0) || String(a.package_type || '').localeCompare(String(b.package_type || '')) || a.id - b.id);
  const known = SPEC_SECTIONS.map(([k]) => k);
  const sections = [...SPEC_SECTIONS, ['other', 'Other']].map(([key, label]) => {
    const inSection = own.filter(r => { const c = byId.get(r.parameter_id).category; return key === 'other' ? !known.includes(c) : c === key; });
    const groups = [];
    for (const r of inSection) {
      const last = groups[groups.length - 1];
      if (last && last.param.id === r.parameter_id) last.rules.push(r);
      else groups.push({ param: byId.get(r.parameter_id), rules: [r] });
    }
    return { key, label, params: groups };
  });
  return sections.filter(s => s.params.length);
}

/** The newest version of a sheet (by date, then version text), or null. */
function specLatestVersion(versions, stage) {
  return (versions || []).filter(v => v.stage === stage)
    .sort((a, b) => String(b.issued_on).localeCompare(String(a.issued_on)) || String(b.version).localeCompare(String(a.version), undefined, { numeric: true }))[0] || null;
}

const specHasLimits = (r) => ['tl_low', 'cl_low', 'cl_high', 'tl_high'].some(f => r[f] !== null && r[f] !== undefined);
/** The When text of a rule: the conditions the app applies, then the one in words. */
function specWhen(r) {
  const nameOf = (id) => (typeof specAdmin !== 'undefined' && specAdmin.params.find(p => p.id === id)?.name) || '?';
  return [typeof ruleCondition === 'function' ? ruleCondition(r, nameOf) : '', r.condition_text || ''].filter(Boolean).join(' · ');
}

async function loadSpecBibleSection() {
  const container = document.getElementById('spec-bible-content');
  const [{ data: params, error: e1 }, { data: rules, error: e2 }, { data: versions, error: e3 }, canEdit, { data: hist }] = await Promise.all([
    supabaseClient.from('lab_parameters').select('id, code, name, unit, category, recipe_target, sort_order, is_active').order('sort_order'),
    supabaseClient.from('lab_spec_rules').select('*').order('id'),
    supabaseClient.from('lab_spec_versions').select('id, stage, version, issued_on, change, initials').order('issued_on'),
    magBewerkenModule('settings_qa'),
    supabaseClient.from('lab_spec_rules_history')
      .select('rule_id, changed_at, action, old_values, new_values, changed_by_user:users!lab_spec_rules_history_changed_by_fkey(name)')
      .order('changed_at', { ascending: false }).limit(20),
  ]);
  if (e1 || e2 || e3) {
    container.innerHTML = `<p class="jopen-form-melding fout">Could not load the spec bible: ${escapeHtml((e1 || e2 || e3).message)}</p>`;
    return;
  }
  Object.assign(specAdmin, { params, rules, versions: versions || [], canEdit, hist: hist || [] });
  renderSpecBible();
}

const specParamName = (id) => specAdmin.params.find(p => p.id === id)?.name || '?';
const specDay = (d) => (d ? new Date(d + 'T00:00:00').toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' }) : '');

function renderSpecBible() {
  const container = document.getElementById('spec-bible-content');
  const { stage, canEdit } = specAdmin;
  const counts = Object.fromEntries(SPEC_STAGES.map(([k]) => [k, specAdmin.rules.filter(r => r.stage === k).length]));
  const sheet = specSheet(specAdmin.rules, specAdmin.params, stage);
  const latest = specLatestVersion(specAdmin.versions, stage);
  const cols = canEdit ? 12 : 11;

  const body = sheet.map(sec => `<tr class="spec-section"><td colspan="${cols}">${escapeHtml(sec.label)}</td></tr>` +
    sec.params.map(({ param, rules }) => rules.map((r, i) => {
      const c = specLimitCells(r, param);
      const when = specWhen(r);
      return `<tr class="spec-row${i === rules.length - 1 ? ' spec-last' : ''}${r.is_active ? '' : ' spec-off'}" data-rule="${r.id}">
        ${i === 0 ? `<td class="spec-param" rowspan="${rules.length}">${escapeHtml(param.name)}</td><td class="spec-unitcol" rowspan="${rules.length}">${escapeHtml(param.unit || '')}</td>` : ''}
        <td class="spec-when">${when ? escapeHtml(when) : '<span class="spec-all">all beers</span>'}${r.is_active ? '' : ' <span class="spec-offchip">Not in use</span>'}</td>
        ${specHasLimits(r) ? `<td class="spec-tl">${escapeHtml(c.tlLow)}</td><td class="spec-cl">${escapeHtml(c.clLow)}</td>
        <td class="spec-target">${escapeHtml(c.target)}</td>
        <td class="spec-cl">${escapeHtml(c.clHigh)}</td><td class="spec-tl">${escapeHtml(c.tlHigh)}</td>`
        : `<td class="spec-spectext" colspan="5">${escapeHtml(r.spec_text || '')}</td>`}
        <td class="spec-text">${escapeHtml(r.comment || '')}</td>
        <td class="spec-text">${escapeHtml(r.frequency || '')}</td>
        <td class="spec-text">${escapeHtml(r.recorded_in || '')}</td>
        ${canEdit ? `<td class="spec-edit"><button type="button" class="spec-pencil" data-edit="${r.id}" title="Change this rule" aria-label="Change the rule for ${escapeHtml(param.name)}">✎</button></td>` : ''}
      </tr>`;
    }).join('')).join('')).join('');

  const versionRows = specAdmin.versions.filter(v => v.stage === stage)
    .sort((a, b) => String(a.issued_on).localeCompare(String(b.issued_on)))
    .map(v => `<tr><td><b>${escapeHtml(v.version)}</b></td><td>${escapeHtml(specDay(v.issued_on))}</td><td>${escapeHtml(v.change)}</td><td>${escapeHtml(v.initials || '')}</td>
      ${canEdit ? `<td class="spec-edit"><button type="button" class="spec-pencil" data-version="${v.id}" title="Change this version">✎</button></td>` : ''}</tr>`).join('');

  const histRows = specAdmin.hist.map(h => {
    const r = h.new_values || h.old_values || {};
    const what = `${specParamName(r.parameter_id)} · ${specStageLabel(r.stage)}${specWhen(r) ? ' · ' + specWhen(r) : ''}`;
    const lim = (v) => v ? `${specShow(v.tl_low) || '…'} / ${specShow(v.cl_low) || '…'} / ${specShow(v.cl_high) || '…'} / ${specShow(v.tl_high) || '…'}${v.is_active === false ? ' (not in use)' : ''}` : '—';
    return `<tr><td>${new Date(h.changed_at).toLocaleString('en-GB')}</td><td>${escapeHtml(h.changed_by_user?.name || '—')}</td>
      <td>${escapeHtml(what)}</td><td>${escapeHtml(lim(h.old_values))}</td><td>${escapeHtml(lim(h.new_values))}</td></tr>`;
  }).join('');

  container.innerHTML = `
    <div class="jopen-seg" role="group" aria-label="Stage" id="spec-stages">
      ${SPEC_STAGES.map(([k, l]) => `<button type="button" data-stage="${k}" aria-pressed="${k === stage}">${escapeHtml(l)} <span class="jopen-tab-count">(${counts[k]})</span></button>`).join('')}
    </div>
    <div class="spec-sheethead">
      <div><div class="spec-sheettitle">${escapeHtml(SPEC_SHEETS[stage] || specStageLabel(stage))} specifications</div>
        <div class="spec-sheetmeta">Laboratorium${latest ? ` · version <b>${escapeHtml(latest.version)}</b> of ${escapeHtml(specDay(latest.issued_on))}${latest.initials ? ` · ${escapeHtml(latest.initials)}` : ''}` : ' · no version yet'}</div></div>
      ${canEdit ? '<button type="button" class="spec-primary" id="spec-add-btn">+ Add rule</button>' : ''}
    </div>
    <div class="spec-scroll">
    <table class="spec-sheet">
      <thead><tr><th>Parameter</th><th>Unit</th><th>When</th>
        <th class="spec-h-tl">TL −</th><th class="spec-h-cl">CL −</th><th class="spec-h-target">Target or range</th><th class="spec-h-cl">CL +</th><th class="spec-h-tl">TL +</th>
        <th>Comments</th><th>Minimum frequency</th><th>Recorded in</th>${canEdit ? '<th></th>' : ''}</tr></thead>
      <tbody>${body || `<tr><td colspan="${cols}">No rules for ${escapeHtml(specStageLabel(stage))}.</td></tr>`}</tbody>
    </table></div>
    <p class="spec-legend">Target "recipe": the beer's own target from its recipe spec. "−0.2 / +0.2": the limit lies that far below / above the target. A number without a sign is the limit itself (e.g. TL + 25 cfu/100 ml). Past CL is a warning; past TL is out of spec. A band "1.2 – < 5.6" includes 1.2 and ends before 5.6. Results keep the limits they were judged against.</p>
    <h3 class="water-sub">Document history</h3>
    <table class="cat-tabel spec-versions"><thead><tr><th>Version</th><th>Date</th><th>Action</th><th>Initials</th>${canEdit ? '<th></th>' : ''}</tr></thead>
      <tbody>${versionRows || `<tr><td colspan="5">—</td></tr>`}</tbody></table>
    ${canEdit ? '<button type="button" class="spec-linkbtn" id="spec-version-add">+ Add version</button>' : ''}
    <details class="spec-hist"><summary>Change log of the rules (last 20)</summary>
    <table class="cat-tabel water-hist"><thead><tr><th>When</th><th>By</th><th>Rule</th><th>Was (TL− / CL− / CL+ / TL+)</th><th>Now</th></tr></thead>
      <tbody>${histRows || '<tr><td colspan="5">—</td></tr>'}</tbody></table></details>`;
  container.querySelectorAll('#spec-stages button').forEach(b => b.addEventListener('click', () => { specAdmin.stage = b.dataset.stage; renderSpecBible(); }));
  container.querySelectorAll('[data-edit]').forEach(b => b.addEventListener('click', () => openSpecRuleDialog(specAdmin.rules.find(r => r.id === Number(b.dataset.edit)))));
  container.querySelectorAll('[data-version]').forEach(b => b.addEventListener('click', () => openSpecVersionDialog(specAdmin.versions.find(v => v.id === Number(b.dataset.version)))));
  document.getElementById('spec-add-btn')?.addEventListener('click', () => openSpecRuleDialog(null));
  document.getElementById('spec-version-add')?.addEventListener('click', () => openSpecVersionDialog(null));
}

function specMessage(text, ok, el) {
  const target = el || document.getElementById('spec-bible-message');
  target.textContent = text;
  target.className = 'jopen-form-melding' + (ok === true ? ' ok' : ok === false ? ' fout' : '');
}

// Checks shared by edit and add; returns an error text or ''.
function specCheck(row) {
  const lim = ['tl_low', 'cl_low', 'cl_high', 'tl_high'];
  if (lim.some(f => Number.isNaN(row[f]))) return 'The limits must be numbers (or empty).';
  if (lim.every(f => row[f] === null) && !String(row.spec_text || '').trim()) return 'Give at least one limit, or the spec in words.';
  if (row.limit_mode === 'deviation' && lim.some(f => row[f] !== null && row[f] < 0)) return 'A ± limit is a distance: it cannot be negative.';
  if (row.tl_low !== null && row.cl_low !== null && (row.limit_mode === 'deviation' ? row.cl_low > row.tl_low : row.cl_low < row.tl_low)) return 'CL− must lie within TL−.';
  if (row.tl_high !== null && row.cl_high !== null && row.cl_high > row.tl_high) return 'CL+ must lie within TL+.';
  if ([row.band_from, row.band_to, row.target_value].some(Number.isNaN)) return 'Band and target must be numbers (or empty).';
  if (row.band_parameter_id && row.band_from === null && row.band_to === null) return 'Give the band from and/or to.';
  if (row.band_from !== null && row.band_to !== null && row.band_from !== undefined && row.band_to !== undefined && row.band_from >= row.band_to) return 'The band must end above where it starts.';
  if (!String(row.bible_version || '').trim()) return 'Give the bible version.';
  return '';
}

/** A dialog on top of the page; returns { overlay, q, close }. */
function specDialog(title, inner) {
  const overlay = document.createElement('div');
  overlay.className = 'spec-overlay';
  overlay.innerHTML = `<div class="spec-dialog" role="dialog" aria-modal="true" aria-label="${escapeHtml(title)}"><h3>${escapeHtml(title)}</h3>${inner}</div>`;
  document.body.appendChild(overlay);
  const close = () => { overlay.remove(); document.removeEventListener('keydown', esc); };
  const esc = (e) => { if (e.key === 'Escape') close(); };
  document.addEventListener('keydown', esc);
  overlay.addEventListener('click', (e) => { if (e.target === overlay) close(); });
  return { overlay, q: (id) => overlay.querySelector('#' + id), close };
}

function openSpecRuleDialog(rule) {
  const isNew = !rule;
  const r = rule || { stage: specAdmin.stage, limit_mode: 'deviation', is_active: true,
    bible_version: specAdmin.rules.find(x => x.stage === specAdmin.stage)?.bible_version || '' };
  const opt = (v, l, cur) => `<option value="${escapeHtml(String(v))}"${String(cur ?? '') === String(v) ? ' selected' : ''}>${escapeHtml(l)}</option>`;
  const num = (id, v, label, cls = '') => `<label class="${cls}">${label}<input type="text" inputmode="decimal" id="sr-${id}" value="${escapeHtml(specShow(v))}" /></label>`;
  const bandParams = specAdmin.params.filter(p => p.recipe_target && p.recipe_target !== 'co2_by_package');
  const { q, close } = specDialog(isNew ? `Add a rule to ${specStageLabel(r.stage)}` : `${specParamName(r.parameter_id)} · ${specStageLabel(r.stage)}`, `
    <div class="spec-form">
      <label class="spec-wide">Parameter <select id="sr-param"${isNew ? '' : ' disabled'}>${specAdmin.params.filter(p => p.is_active || r.stage === 'fermentation' || p.id === r.parameter_id).map(p => opt(p.id, p.name + (p.unit ? ` (${p.unit})` : ''), r.parameter_id)).join('')}</select></label>
      <label class="spec-wide">Limits are <select id="sr-mode">${opt('deviation', '± from the target', r.limit_mode)}${opt('absolute', 'values (the limit itself)', r.limit_mode)}</select></label>
      <fieldset class="spec-fs"><legend>When (leave empty for all beers)</legend>
        <label>Band on the recipe target of <select id="sr-band"><option value="">— no band —</option>${bandParams.map(p => opt(p.id, p.name, r.band_parameter_id)).join('')}</select></label>
        ${num('from', r.band_from, 'From (included)')}${num('to', r.band_to, 'Up to (not included)')}
        <label>Oxygen group <select id="sr-group">${opt('', 'all', r.beer_group)}${opt(1, '1', r.beer_group)}${opt(2, '2', r.beer_group)}</select></label>
        <label>Package <select id="sr-package">${opt('', 'all', r.package_type)}${LAB_PACKAGES.map(([k, l]) => opt(k, l, r.package_type)).join('')}</select></label>
        <label class="spec-wide">Condition in words (shown only, not applied) <input type="text" id="sr-condition" value="${escapeHtml(r.condition_text || '')}" placeholder="e.g. Lag phase, Lager yeast type" /></label>
      </fieldset>
      <fieldset class="spec-fs spec-limits"><legend>Limits</legend>
        ${num('tl_low', r.tl_low, 'TL −', 'spec-f-tl')}${num('cl_low', r.cl_low, 'CL −', 'spec-f-cl')}
        <label class="spec-f-target">Target<input type="text" inputmode="decimal" id="sr-target" value="${escapeHtml(specShow(r.target_value))}" placeholder="recipe" /></label>
        ${num('cl_high', r.cl_high, 'CL +', 'spec-f-cl')}${num('tl_high', r.tl_high, 'TL +', 'spec-f-tl')}
      </fieldset>
      <label class="spec-wide">Spec in words (when there are no limits, e.g. organoleptic) <textarea id="sr-spectext" rows="3">${escapeHtml(r.spec_text || '')}</textarea></label>
      <label class="spec-wide">Comments <textarea id="sr-comment" rows="2">${escapeHtml(r.comment || '')}</textarea></label>
      <label>Minimum frequency <input type="text" id="sr-frequency" value="${escapeHtml(r.frequency || '')}" /></label>
      <label>Recorded in <input type="text" id="sr-recorded" value="${escapeHtml(r.recorded_in || '')}" placeholder="e.g. Control charts, Batch report" /></label>
      <label>Bible version <input type="text" id="sr-version" value="${escapeHtml(r.bible_version || '')}" /></label>
      <label class="spec-check"><input type="checkbox" id="sr-active"${r.is_active ? ' checked' : ''} /> In use</label>
    </div>
    <p class="jopen-form-melding" id="sr-msg"></p>
    <div class="spec-actions">
      <button type="button" class="spec-primary" id="sr-save">${isNew ? 'Add rule' : 'Save'}</button>
      <button type="button" class="spec-linkbtn" id="sr-cancel">Cancel</button>
      ${isNew ? '' : '<button type="button" class="spec-delete" id="sr-delete">Delete rule</button>'}
    </div>`);
  q('sr-cancel').addEventListener('click', close);
  q('sr-save').addEventListener('click', async () => {
    const v = (id) => q('sr-' + id).value;
    const band = v('band');
    const row = {
      limit_mode: v('mode'),
      band_parameter_id: band ? Number(band) : null,
      band_from: band ? specNum(v('from')) : null,
      band_to: band ? specNum(v('to')) : null,
      beer_group: v('group') ? Number(v('group')) : null,
      package_type: v('package') || null,
      target_value: specNum(v('target')),
      tl_low: specNum(v('tl_low')), cl_low: specNum(v('cl_low')), cl_high: specNum(v('cl_high')), tl_high: specNum(v('tl_high')),
      comment: v('comment').trim() || null,
      frequency: v('frequency').trim() || null,
      recorded_in: v('recorded').trim() || null,
      condition_text: v('condition').trim() || null,
      spec_text: v('spectext').trim() || null,
      bible_version: v('version').trim(),
      is_active: q('sr-active').checked,
    };
    const paramId = isNew ? Number(v('param')) : r.parameter_id;
    const p = specAdmin.params.find(x => x.id === paramId);
    const err = specCheck(row) || (row.limit_mode === 'deviation' && row.target_value === null && !p?.recipe_target && row.stage !== 'fermentation' && r.stage !== 'fermentation'
      ? `${p?.name} has no target in the recipe: give a fixed target or use values.` : '');
    if (err) return specMessage(err, false, q('sr-msg'));
    const { error } = isNew
      ? await supabaseClient.from('lab_spec_rules').insert({ ...row, parameter_id: paramId, stage: r.stage })
      : await supabaseClient.from('lab_spec_rules').update(row).eq('id', r.id);
    if (error) return specMessage((isNew ? 'Could not add the rule: ' : 'Save failed: ') + error.message, false, q('sr-msg'));
    close();
    specMessage(isNew ? 'Rule added.' : 'Saved.', true);
    loadSpecBibleSection();
  });
  q('sr-delete')?.addEventListener('click', async () => {
    if (!confirm(`Delete the rule for ${specParamName(r.parameter_id)} (${specStageLabel(r.stage)})? Old results keep their limits; the change is logged. To stop using a rule for now, untick "In use" instead.`)) return;
    const { error } = await supabaseClient.from('lab_spec_rules').delete().eq('id', r.id);
    if (error) return specMessage('Delete failed: ' + error.message, false, q('sr-msg'));
    close();
    specMessage('Deleted.', true);
    loadSpecBibleSection();
  });
}

function openSpecVersionDialog(version) {
  const isNew = !version;
  const today = new Date().toISOString().slice(0, 10);
  const v0 = version || { stage: specAdmin.stage, version: '', issued_on: today, change: '', initials: '' };
  const { q, close } = specDialog(isNew ? `New version of ${SPEC_SHEETS[v0.stage]} specifications` : `Version ${v0.version} · ${SPEC_SHEETS[v0.stage]}`, `
    <div class="spec-form">
      <label>Version <input type="text" id="sv-version" value="${escapeHtml(v0.version)}" placeholder="e.g. v4" /></label>
      <label>Date <input type="date" id="sv-date" value="${escapeHtml(v0.issued_on || '')}" /></label>
      <label>Initials <input type="text" id="sv-initials" value="${escapeHtml(v0.initials || '')}" /></label>
      <label class="spec-wide">Action (what changed) <textarea id="sv-change" rows="2">${escapeHtml(v0.change)}</textarea></label>
    </div>
    <p class="jopen-form-melding" id="sv-msg"></p>
    <div class="spec-actions">
      <button type="button" class="spec-primary" id="sv-save">${isNew ? 'Add version' : 'Save'}</button>
      <button type="button" class="spec-linkbtn" id="sv-cancel">Cancel</button>
      ${isNew ? '' : '<button type="button" class="spec-delete" id="sv-delete">Delete version</button>'}
    </div>`);
  q('sv-cancel').addEventListener('click', close);
  q('sv-save').addEventListener('click', async () => {
    const row = { version: q('sv-version').value.trim(), issued_on: q('sv-date').value, change: q('sv-change').value.trim(), initials: q('sv-initials').value.trim() || null };
    if (!row.version || !row.issued_on || !row.change) return specMessage('Give the version, the date and what changed.', false, q('sv-msg'));
    const { error } = isNew
      ? await supabaseClient.from('lab_spec_versions').insert({ ...row, stage: v0.stage })
      : await supabaseClient.from('lab_spec_versions').update(row).eq('id', version.id);
    if (error) return specMessage('Save failed: ' + error.message, false, q('sv-msg'));
    close();
    specMessage('Saved.', true);
    loadSpecBibleSection();
  });
  q('sv-delete')?.addEventListener('click', async () => {
    if (!confirm(`Delete version ${version.version} from the document history?`)) return;
    const { error } = await supabaseClient.from('lab_spec_versions').delete().eq('id', version.id);
    if (error) return specMessage('Delete failed: ' + error.message, false, q('sv-msg'));
    close();
    loadSpecBibleSection();
  });
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { specCheck, specNum, specLimitCells, specSheet, specLatestVersion, specWhen, specHasLimits };
}
