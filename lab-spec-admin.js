// ============================================================================
// lab-spec-admin.js — Settings › Quality Assurance › Spec bible.
//
// The allowed deviation per parameter and stage (lab_spec_rules), edited by
// roles with edit rights on "settings_qa". The TARGET of a beer is not here:
// it comes from the recipe (recipe_specs) and is changed only there.
// Every change is logged in lab_spec_rules_history by a trigger.
// Loaded by settings.html (section "spec-bible"); needs lab.js.
// ============================================================================

const specAdmin = { stage: 'hbt', params: [], rules: [], canEdit: false };

const specNum = (text) => {
  const t = String(text ?? '').trim().replace(',', '.');
  if (t === '') return null;
  const n = Number(t);
  return Number.isFinite(n) ? n : NaN;
};
const specShow = (v) => (v === null || v === undefined ? '' : String(Number(v)));

async function loadSpecBibleSection() {
  const container = document.getElementById('spec-bible-content');
  const [{ data: params, error: e1 }, { data: rules, error: e2 }, canEdit, { data: hist }] = await Promise.all([
    supabaseClient.from('lab_parameters').select('id, code, name, unit, category, recipe_target, sort_order, is_active').order('sort_order'),
    supabaseClient.from('lab_spec_rules').select('*').order('id'),
    magBewerkenModule('settings_qa'),
    supabaseClient.from('lab_spec_rules_history')
      .select('rule_id, changed_at, action, old_values, new_values, changed_by_user:users!lab_spec_rules_history_changed_by_fkey(name)')
      .order('changed_at', { ascending: false }).limit(20),
  ]);
  if (e1 || e2) {
    container.innerHTML = `<p class="jopen-form-melding fout">Could not load the spec bible: ${escapeHtml((e1 || e2).message)}</p>`;
    return;
  }
  Object.assign(specAdmin, { params, rules, canEdit, hist: hist || [] });
  renderSpecBible();
}

const specParamName = (id) => specAdmin.params.find(p => p.id === id)?.name || '?';

function renderSpecBible() {
  const container = document.getElementById('spec-bible-content');
  const { stage, canEdit } = specAdmin;
  const dis = canEdit ? '' : 'disabled';
  const rules = specAdmin.rules.filter(r => r.stage === stage).sort((a, b) => {
    const pa = specAdmin.params.find(p => p.id === a.parameter_id), pb = specAdmin.params.find(p => p.id === b.parameter_id);
    return (pa?.sort_order ?? 0) - (pb?.sort_order ?? 0) || (Number(a.band_from) || 0) - (Number(b.band_from) || 0) || a.id - b.id;
  });
  const counts = Object.fromEntries(LAB_STAGES.map(([k]) => [k, specAdmin.rules.filter(r => r.stage === k).length]));
  const numInput = (r, f) => `<input type="text" inputmode="decimal" class="spec-num" data-field="${f}" value="${specShow(r[f])}" ${dis} />`;
  const rows = rules.map(r => {
    const p = specAdmin.params.find(x => x.id === r.parameter_id);
    const target = r.target_value !== null ? specShow(r.target_value)
      : (p?.recipe_target ? `recipe${Number(r.target_offset) ? ` + ${specShow(r.target_offset)}` : ''}` : '—');
    return `<tr data-rule="${r.id}"${r.is_active ? '' : ' class="spec-inactive"'}>
      <td>${escapeHtml(p?.name || '?')}${p?.unit ? ` <span class="spec-unit">${escapeHtml(p.unit)}</span>` : ''}</td>
      <td>${escapeHtml(ruleCondition(r, specParamName)) || '<span class="spec-unit">all</span>'}</td>
      <td>${r.limit_mode === 'deviation' ? '±' : 'value'}</td>
      <td>${escapeHtml(target)}</td>
      <td>${numInput(r, 'tl_low')}</td><td>${numInput(r, 'cl_low')}</td><td>${numInput(r, 'cl_high')}</td><td>${numInput(r, 'tl_high')}</td>
      <td><input type="text" data-field="frequency" value="${escapeHtml(r.frequency || '')}" ${dis} /></td>
      <td><input type="text" data-field="comment" value="${escapeHtml(r.comment || '')}" ${dis} /></td>
      <td><input type="text" data-field="bible_version" value="${escapeHtml(r.bible_version)}" ${dis} /></td>
      <td style="text-align:center;"><input type="checkbox" data-field="is_active"${r.is_active ? ' checked' : ''} ${dis} aria-label="Active" /></td>
      ${canEdit ? `<td style="white-space:nowrap;"><button type="button" class="spec-save" data-save="${r.id}">Save</button> <button type="button" class="spec-delete" data-delete="${r.id}" title="Delete rule">✕</button></td>` : ''}
    </tr>`;
  }).join('');
  const physical = specAdmin.params.filter(p => p.is_active);
  const addRow = canEdit ? `<h3 class="water-sub">Add a rule to ${escapeHtml(labStageLabel(stage))}</h3>
    <div class="spec-add">
      <label>Parameter <select id="spec-new-param">${physical.map(p => `<option value="${p.id}">${escapeHtml(p.name)}</option>`).join('')}</select></label>
      <label>Limits are <select id="spec-new-mode"><option value="deviation">± from the target</option><option value="absolute">values</option></select></label>
      <label>Band on the target of <select id="spec-new-band"><option value="">— no band —</option>${specAdmin.params.filter(p => p.recipe_target && p.recipe_target !== 'co2_by_package').map(p => `<option value="${p.id}">${escapeHtml(p.name)}</option>`).join('')}</select></label>
      <label>Band from <input type="text" inputmode="decimal" id="spec-new-from" /></label>
      <label>Band to <input type="text" inputmode="decimal" id="spec-new-to" /></label>
      <label>Oxygen group <select id="spec-new-group"><option value="">all</option><option value="1">1</option><option value="2">2</option></select></label>
      <label>Package <select id="spec-new-package"><option value="">all</option>${LAB_PACKAGES.map(([k, l]) => `<option value="${k}">${escapeHtml(l)}</option>`).join('')}</select></label>
      <label>Fixed target <input type="text" inputmode="decimal" id="spec-new-target" placeholder="empty = recipe" /></label>
      <label>TL− <input type="text" inputmode="decimal" id="spec-new-tl_low" /></label>
      <label>CL− <input type="text" inputmode="decimal" id="spec-new-cl_low" /></label>
      <label>CL+ <input type="text" inputmode="decimal" id="spec-new-cl_high" /></label>
      <label>TL+ <input type="text" inputmode="decimal" id="spec-new-tl_high" /></label>
      <label>Frequency <input type="text" id="spec-new-frequency" /></label>
      <label>Bible version <input type="text" id="spec-new-version" value="${escapeHtml(rules[0]?.bible_version || '')}" /></label>
      <label class="spec-add-wide">Comment <input type="text" id="spec-new-comment" /></label>
    </div>
    <button type="button" class="water-opslaan-btn" id="spec-add-btn">Add rule</button>` : '';
  const histRows = specAdmin.hist.map(h => {
    const r = h.new_values || h.old_values || {};
    const what = `${specParamName(r.parameter_id)} · ${labStageLabel(r.stage)}${ruleCondition(r, specParamName) ? ' · ' + ruleCondition(r, specParamName) : ''}`;
    const lim = (v) => v ? `${specShow(v.tl_low) || '…'} / ${specShow(v.cl_low) || '…'} / ${specShow(v.cl_high) || '…'} / ${specShow(v.tl_high) || '…'}${v.is_active === false ? ' (off)' : ''}` : '—';
    return `<tr><td>${new Date(h.changed_at).toLocaleString('en-GB')}</td><td>${escapeHtml(h.changed_by_user?.name || '—')}</td>
      <td>${escapeHtml(what)}</td><td>${escapeHtml(lim(h.old_values))}</td><td>${escapeHtml(lim(h.new_values))}</td></tr>`;
  }).join('');
  container.innerHTML = `
    <div class="jopen-seg" role="group" aria-label="Stage" id="spec-stages">
      ${LAB_STAGES.map(([k, l]) => `<button type="button" data-stage="${k}" aria-pressed="${k === stage}">${escapeHtml(l)} <span class="jopen-tab-count">(${counts[k]})</span></button>`).join('')}
    </div>
    <div style="overflow-x:auto;">
    <table class="cat-tabel spec-tabel">
      <thead><tr><th>Parameter</th><th>When</th><th>Limits</th><th>Target</th><th>TL−</th><th>CL−</th><th>CL+</th><th>TL+</th><th>Frequency</th><th>Comment</th><th>Bible version</th><th>Active</th>${canEdit ? '<th></th>' : ''}</tr></thead>
      <tbody>${rows || `<tr><td colspan="13">No rules for ${escapeHtml(labStageLabel(stage))}.</td></tr>`}</tbody>
    </table></div>
    <p style="font-size:0.82em; color:#6b6b6b; margin:4px 0 0;">"±": TL− and CL− are subtracted from the target, CL+ and TL+ added. "value": the limits are the values themselves (e.g. TL+ 25 cfu/100 ml). Empty = no limit on that side. CL is a warning only; past TL is out of spec. Results keep the limits they were judged against.</p>
    ${addRow}
    <h3 class="water-sub">History</h3>
    <table class="cat-tabel water-hist"><thead><tr><th>When</th><th>By</th><th>Rule</th><th>Was (TL− / CL− / CL+ / TL+)</th><th>Now</th></tr></thead>
      <tbody>${histRows || '<tr><td colspan="5">—</td></tr>'}</tbody></table>`;
  container.querySelectorAll('#spec-stages button').forEach(b => b.addEventListener('click', () => { specAdmin.stage = b.dataset.stage; renderSpecBible(); }));
  container.querySelectorAll('[data-save]').forEach(b => b.addEventListener('click', () => saveSpecRule(Number(b.dataset.save))));
  container.querySelectorAll('[data-delete]').forEach(b => b.addEventListener('click', () => deleteSpecRule(Number(b.dataset.delete))));
  const addBtn = document.getElementById('spec-add-btn');
  if (addBtn) addBtn.addEventListener('click', addSpecRule);
}

function specMessage(text, ok) {
  const el = document.getElementById('spec-bible-message');
  el.textContent = text;
  el.className = 'jopen-form-melding' + (ok === true ? ' ok' : ok === false ? ' fout' : '');
}

// Checks shared by edit and add; returns an error text or ''.
function specCheck(row) {
  const lim = ['tl_low', 'cl_low', 'cl_high', 'tl_high'];
  if (lim.some(f => Number.isNaN(row[f]))) return 'The limits must be numbers (or empty).';
  if (lim.every(f => row[f] === null)) return 'Give at least one limit.';
  if (row.limit_mode === 'deviation' && lim.some(f => row[f] !== null && row[f] < 0)) return 'A ± limit is a distance: it cannot be negative.';
  if (row.tl_low !== null && row.cl_low !== null && (row.limit_mode === 'deviation' ? row.cl_low > row.tl_low : row.cl_low < row.tl_low)) return 'CL− must lie within TL−.';
  if (row.tl_high !== null && row.cl_high !== null && row.cl_high > row.tl_high && row.limit_mode === 'absolute') return 'CL+ must lie within TL+.';
  if (row.tl_high !== null && row.cl_high !== null && row.cl_high > row.tl_high && row.limit_mode === 'deviation') return 'CL+ must lie within TL+.';
  if (!String(row.bible_version || '').trim()) return 'Give the bible version.';
  return '';
}

async function saveSpecRule(id) {
  const tr = document.querySelector(`#spec-bible-content tr[data-rule="${id}"]`);
  const old = specAdmin.rules.find(r => r.id === id);
  const row = {};
  tr.querySelectorAll('[data-field]').forEach(el => {
    const f = el.dataset.field;
    if (f === 'is_active') row[f] = el.checked;
    else if (['frequency', 'comment', 'bible_version'].includes(f)) row[f] = el.value.trim() || null;
    else row[f] = specNum(el.value);
  });
  const err = specCheck({ ...row, limit_mode: old.limit_mode });
  if (err) return specMessage(err, false);
  const { error } = await supabaseClient.from('lab_spec_rules').update(row).eq('id', id);
  if (error) return specMessage('Save failed: ' + error.message, false);
  specMessage('Saved.', true);
  loadSpecBibleSection();
}

async function deleteSpecRule(id) {
  const r = specAdmin.rules.find(x => x.id === id);
  if (!confirm(`Delete the rule for ${specParamName(r.parameter_id)} (${labStageLabel(r.stage)})? Old results keep their limits; the change is logged. To stop using a rule for now, untick Active instead.`)) return;
  const { error } = await supabaseClient.from('lab_spec_rules').delete().eq('id', id);
  if (error) return specMessage('Delete failed: ' + error.message, false);
  specMessage('Deleted.', true);
  loadSpecBibleSection();
}

async function addSpecRule() {
  const v = (id) => document.getElementById('spec-new-' + id).value;
  const band = v('band');
  const row = {
    parameter_id: Number(v('param')),
    stage: specAdmin.stage,
    limit_mode: v('mode'),
    band_parameter_id: band ? Number(band) : null,
    band_from: band ? specNum(v('from')) : null,
    band_to: band ? specNum(v('to')) : null,
    beer_group: v('group') ? Number(v('group')) : null,
    package_type: v('package') || null,
    target_value: specNum(v('target')),
    tl_low: specNum(v('tl_low')), cl_low: specNum(v('cl_low')), cl_high: specNum(v('cl_high')), tl_high: specNum(v('tl_high')),
    frequency: v('frequency').trim() || null,
    comment: v('comment').trim() || null,
    bible_version: v('version').trim(),
  };
  if ([row.band_from, row.band_to, row.target_value].some(Number.isNaN)) return specMessage('Band and target must be numbers (or empty).', false);
  if (band && row.band_from === null && row.band_to === null) return specMessage('Give the band from and/or to.', false);
  const p = specAdmin.params.find(x => x.id === row.parameter_id);
  if (row.limit_mode === 'deviation' && row.target_value === null && !p?.recipe_target) return specMessage(`${p?.name} has no target in the recipe: give a fixed target or use values.`, false);
  const err = specCheck(row);
  if (err) return specMessage(err, false);
  const { error } = await supabaseClient.from('lab_spec_rules').insert(row);
  if (error) return specMessage('Could not add the rule: ' + error.message, false);
  specMessage('Rule added.', true);
  loadSpecBibleSection();
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { specCheck, specNum };
}
