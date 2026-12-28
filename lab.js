// ============================================================================
// lab.js — shared logic of the Lab module (lab.html, Settings › Spec bible).
//
// * judge(): the same verdict as the database function lab_judge(); the page
//   uses it to colour a value while it is typed, the database stores the real
//   verdict on save. Keep the two in step (tests/lab.test.js).
// * Limits text, "far outside" check, instrument groups, stages, the status
//   per tank and the FTR share of a sample list.
// Browser + Node (tests/lab.test.js).
// ============================================================================

const LAB_STAGES = [
  ['fermentation', 'Fermentation'],
  ['lagering', 'Lagering'],
  ['processing', 'Processing'],
  ['hbt', 'HBT'],
  ['end_product', 'End product'],
];
const labStageLabel = (code) => (LAB_STAGES.find(s => s[0] === code) || [code, code || '—'])[1];

const LAB_PACKAGES = [['bottle', 'Bottle'], ['can', 'Can'], ['keg', 'Keg']];

// Instrument groups: the tabs of Result entry and the columns of Status by
// tank. A parameter that is in no group is entered under "Other".
const LAB_GROUPS = [
  { key: 'anton_paar', label: 'Anton Paar', codes: ['alcohol', 'final_extract', 'original_extract', 'ph'] },
  { key: 'haze', label: 'Haze', codes: ['turbidity_lab'] },
  { key: 'color_bitterness', label: 'Colour & bitterness', codes: ['color', 'bitterness'] },
  { key: 'foam', label: 'Foam', codes: ['foam'] },
  { key: 'co2_o2', label: 'CO₂ / O₂', codes: ['co2', 'headspace_o2', 'dissolved_o2', 'tpo'] },
  { key: 'tasting', label: 'Tasting', codes: ['taste'] },
  { key: 'other', label: 'Other', codes: ['adf', 'pasteurization', 'sulphite', 'nagardo', 'gluten'] },
];
const labGroupOf = (code) => (LAB_GROUPS.find(g => g.codes.includes(code)) || LAB_GROUPS[LAB_GROUPS.length - 1]).key;

const LAB_VERDICTS = {
  in_spec: 'In spec',
  warning: 'Warning: past CL',
  out_of_spec: 'Out of spec: past TL',
  no_spec: 'No spec',
  no_value: 'Waiting',
};
// Worst first: the verdict a group of results shows.
const LAB_VERDICT_ORDER = ['out_of_spec', 'warning', 'no_value', 'in_spec', 'no_spec'];

/** A typed number: comma or point, empty = null, not a number = NaN. */
function labParseNumber(text) {
  const t = String(text ?? '').trim().replace(',', '.');
  if (t === '') return null;
  const n = Number(t);
  return Number.isFinite(n) ? n : NaN;
}

const isNum = (v) => v !== null && v !== undefined && v !== '' && Number.isFinite(Number(v));
const num = (v) => (isNum(v) ? Number(v) : null);

/**
 * Verdict of one value against absolute limits, like lab_judge() in the
 * database. Bounds are inclusive: a value on TL is still in spec.
 * limits: { tl_low, cl_low, cl_high, tl_high } (null = no limit that side).
 */
function judge(valueType, valueNumber, valueBool, limits) {
  const l = limits || {};
  const tlLow = num(l.tl_low), clLow = num(l.cl_low), clHigh = num(l.cl_high), tlHigh = num(l.tl_high);
  if (valueType === 'number') {
    const v = num(valueNumber);
    if (v === null) return 'no_value';
    if (tlLow === null && clLow === null && clHigh === null && tlHigh === null) return 'no_spec';
    if ((tlLow !== null && v < tlLow) || (tlHigh !== null && v > tlHigh)) return 'out_of_spec';
    if ((clLow !== null && v < clLow) || (clHigh !== null && v > clHigh)) return 'warning';
    return 'in_spec';
  }
  if (valueType === 'presence') {
    if (valueBool === null || valueBool === undefined) return 'no_value';
    if (tlHigh === null) return 'no_spec';
    return valueBool && tlHigh === 0 ? 'out_of_spec' : 'in_spec';
  }
  if (valueType === 'pass_fail') {
    if (valueBool === null || valueBool === undefined) return 'no_value';
    return valueBool ? 'in_spec' : 'out_of_spec';
  }
  return 'no_spec';
}

/** The worst verdict of a list (see LAB_VERDICT_ORDER); empty list = null. */
function worstVerdict(verdicts) {
  let best = null;
  for (const v of verdicts) {
    if (!v) continue;
    if (best === null || LAB_VERDICT_ORDER.indexOf(v) < LAB_VERDICT_ORDER.indexOf(best)) best = v;
  }
  return best;
}

function roundTo(value, decimals) {
  const d = decimals == null ? 2 : decimals;
  return Math.round(Number(value) * 10 ** d) / 10 ** d;
}

/** A number for display with the parameter's decimals ("6.50"). */
function formatValue(value, decimals) {
  if (!isNum(value)) return '–';
  const d = decimals == null ? 2 : decimals;
  return Number(value).toFixed(d);
}

/**
 * Short limits text of a result, as on the mockup:
 *   symmetric deviation  -> "6.5 ±0.8/0.95"   (target ± CL / TL)
 *   asymmetric           -> "6.5 −0.4/−0.9 +0.3/+0.95"
 *   one-sided / absolute -> "≤ 25", "≥ 60", "14 – 16 (13 – 17)"
 */
function formatLimits(r, decimals) {
  if (!r) return '';
  const t = num(r.target), tlLow = num(r.tl_low), clLow = num(r.cl_low), clHigh = num(r.cl_high), tlHigh = num(r.tl_high);
  if (tlLow === null && clLow === null && clHigh === null && tlHigh === null) return '';
  const d = decimals == null ? 2 : decimals;
  const n = (v) => String(roundTo(v, d + 2));
  if (t !== null && tlLow !== null && tlHigh !== null) {
    const dTl = [roundTo(t - tlLow, d + 2), roundTo(tlHigh - t, d + 2)];
    const dCl = [clLow === null ? null : roundTo(t - clLow, d + 2), clHigh === null ? null : roundTo(clHigh - t, d + 2)];
    if (dTl[0] === dTl[1] && dCl[0] === dCl[1]) {
      return dCl[0] === null ? `${n(t)} ±${dTl[0]}` : `${n(t)} ±${dCl[0]}/${dTl[0]}`;
    }
    const low = dCl[0] === null ? `−${dTl[0]}` : `−${dCl[0]}/−${dTl[0]}`;
    const high = dCl[1] === null ? `+${dTl[1]}` : `+${dCl[1]}/+${dTl[1]}`;
    return `${n(t)} ${low} ${high}`;
  }
  if (tlLow === null && clLow === null) return `≤ ${n(tlHigh !== null ? tlHigh : clHigh)}`;
  if (tlHigh === null && clHigh === null) return `≥ ${n(tlLow !== null ? tlLow : clLow)}`;
  const cl = clLow !== null && clHigh !== null ? `${n(clLow)} – ${n(clHigh)}` : '';
  const tl = `${tlLow === null ? '…' : n(tlLow)} – ${tlHigh === null ? '…' : n(tlHigh)}`;
  return cl ? `${cl} (${tl})` : tl;
}

/**
 * True when a value is so far outside the limits that it is probably a typing
 * error (e.g. 2.13 % alcohol on a 6.5 % beer): more than `factor` times the
 * tolerance band away from the nearest TL. The page then asks to confirm.
 */
function isFarOutside(value, r, factor = 1) {
  const v = num(value);
  if (v === null || !r) return false;
  const tlLow = num(r.tl_low), tlHigh = num(r.tl_high), t = num(r.target);
  let band = null;
  if (tlLow !== null && tlHigh !== null) band = tlHigh - tlLow;
  else if (t !== null && tlHigh !== null) band = Math.abs(tlHigh - t) * 2;
  else if (t !== null && tlLow !== null) band = Math.abs(t - tlLow) * 2;
  if (!band || band <= 0) return false;
  if (tlLow !== null && v < tlLow - factor * band) return true;
  if (tlHigh !== null && v > tlHigh + factor * band) return true;
  return false;
}

/** Share of judged results that are not out of spec, in % (null when none). */
function ftrPercent(results) {
  const judged = (results || []).filter(r => ['in_spec', 'warning', 'out_of_spec'].includes(r.verdict));
  if (!judged.length) return null;
  return Math.round(100 * judged.filter(r => r.verdict !== 'out_of_spec').length / judged.length);
}

/**
 * Status by tank: one row per tank + batch, with per instrument group the
 * verdict of its newest sample that has results in that group.
 * samples: [{ id, sampled_at, batch_id, batch_number, beer, stage, tank, results: [{ code, verdict }] }]
 * Returns rows sorted by tank, newest sample first within a tank.
 */
function statusByTank(samples) {
  const rows = new Map();
  const sorted = [...(samples || [])].sort((a, b) => String(b.sampled_at).localeCompare(String(a.sampled_at)));
  for (const s of sorted) {
    const key = `${s.tank || s.location || '—'}|${s.batch_id || ''}`;
    if (!rows.has(key)) {
      rows.set(key, { key, tank: s.tank || s.location || '—', batch_id: s.batch_id, batch_number: s.batch_number,
        beer: s.beer, stage: s.stage, last_sampled_at: s.sampled_at, groups: {} });
    }
    const row = rows.get(key);
    const byGroup = {};
    for (const r of s.results || []) (byGroup[labGroupOf(r.code)] = byGroup[labGroupOf(r.code)] || []).push(r.verdict);
    for (const [g, verdicts] of Object.entries(byGroup)) {
      if (!row.groups[g]) row.groups[g] = { verdict: worstVerdict(verdicts), sampled_at: s.sampled_at, sample_id: s.id };
    }
  }
  return [...rows.values()].sort((a, b) =>
    a.tank.localeCompare(b.tank, 'en', { numeric: true }) || String(b.last_sampled_at).localeCompare(String(a.last_sampled_at)));
}

/**
 * The parameters to tick by default for a new sample at a stage: those with
 * an active spec rule at that stage.
 */
function defaultParameterIds(rules, stage) {
  return [...new Set((rules || []).filter(r => r.is_active && r.stage === stage).map(r => r.parameter_id))];
}

/** A rule's condition as text: "alcohol 1.2 – 5.59", "can", "group 1". */
function ruleCondition(rule, parameterName) {
  const parts = [];
  if (rule.band_parameter_id) {
    const name = parameterName ? parameterName(rule.band_parameter_id) : 'band';
    const from = isNum(rule.band_from) ? Number(rule.band_from) : null;
    const to = isNum(rule.band_to) ? Number(rule.band_to) : null;
    parts.push(from === null ? `${name} ≤ ${to}` : to === null ? `${name} ≥ ${from}` : `${name} ${from} – ${to}`);
  }
  if (rule.beer_group) parts.push(`group ${rule.beer_group}`);
  if (rule.package_type) parts.push((LAB_PACKAGES.find(p => p[0] === rule.package_type) || [0, rule.package_type])[1].toLowerCase());
  return parts.join(' · ');
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    LAB_STAGES, LAB_PACKAGES, LAB_GROUPS, LAB_VERDICTS, LAB_VERDICT_ORDER,
    labStageLabel, labGroupOf, labParseNumber, judge, worstVerdict, formatValue, formatLimits,
    isFarOutside, ftrPercent, statusByTank, defaultParameterIds, ruleCondition,
  };
}
