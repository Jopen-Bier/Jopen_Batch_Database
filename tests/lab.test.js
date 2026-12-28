// node tests/lab.test.js
const assert = require('assert');
const lab = require('../lab.js');

// judge(): the same cases as the database function lab_judge() (checked on a
// local copy of the schema; keep both in step).
const L = { tl_low: 5.6, cl_low: 5.7, cl_high: 7.3, tl_high: 7.45 };
const cases = [
  ['number', 6.5, null, L, 'in_spec'],
  ['number', 7.45, null, L, 'warning'],        // on TL: past CL, not yet out of spec
  ['number', 7.3, null, L, 'in_spec'],         // on CL: no warning yet
  ['number', 7.31, null, L, 'warning'],
  ['number', 5.65, null, L, 'warning'],
  ['number', 7.46, null, L, 'out_of_spec'],
  ['number', 5.59, null, L, 'out_of_spec'],
  ['number', null, null, L, 'no_value'],
  ['number', 3, null, {}, 'no_spec'],
  ['number', 26, null, { tl_high: 25 }, 'out_of_spec'],   // WLN < 25
  ['number', 25, null, { tl_high: 25 }, 'in_spec'],
  ['number', 55, null, { tl_low: 60 }, 'out_of_spec'],    // foam ≥ 60 s
  ['number', 12, null, { cl_high: 10, tl_high: 15 }, 'warning'],
  ['presence', null, true, { tl_high: 0 }, 'out_of_spec'],
  ['presence', null, false, { tl_high: 0 }, 'in_spec'],
  ['presence', null, true, {}, 'no_spec'],
  ['presence', null, null, { tl_high: 0 }, 'no_value'],
  ['pass_fail', null, true, {}, 'in_spec'],
  ['pass_fail', null, false, {}, 'out_of_spec'],
  ['text', null, null, {}, 'no_spec'],
];
for (const [type, n, b, limits, expected] of cases) {
  assert.strictEqual(lab.judge(type, n, b, limits), expected, `${type} ${n} ${b} ${JSON.stringify(limits)}`);
}
// Values as strings from the database (numeric comes back as text sometimes)
assert.strictEqual(lab.judge('number', '7.46', null, { tl_low: '5.6', tl_high: '7.45' }), 'out_of_spec');

// Typed numbers
assert.strictEqual(lab.labParseNumber('6,48'), 6.48);
assert.strictEqual(lab.labParseNumber(' '), null);
assert.ok(Number.isNaN(lab.labParseNumber('6.4x')));

// Worst verdict
assert.strictEqual(lab.worstVerdict(['in_spec', 'warning', 'in_spec']), 'warning');
assert.strictEqual(lab.worstVerdict(['in_spec', 'no_value']), 'no_value');
assert.strictEqual(lab.worstVerdict(['no_spec', 'in_spec']), 'in_spec');
assert.strictEqual(lab.worstVerdict(['out_of_spec', 'no_value']), 'out_of_spec');
assert.strictEqual(lab.worstVerdict([]), null);

// Limits text
assert.strictEqual(lab.formatLimits({ target: 6.5, tl_low: 5.55, cl_low: 5.7, cl_high: 7.3, tl_high: 7.45 }, 2), '6.5 ±0.8/0.95');
assert.strictEqual(lab.formatLimits({ target: 6.5, tl_low: 5.6, cl_low: 5.7, cl_high: 7.3, tl_high: 7.45 }, 2), '6.5 −0.8/−0.9 +0.8/+0.95');
assert.strictEqual(lab.formatLimits({ target: 0, tl_high: 0.049 }, 2), '≤ 0.049');
assert.strictEqual(lab.formatLimits({ tl_high: 25 }, 0), '≤ 25');
assert.strictEqual(lab.formatLimits({ target: 250, tl_low: 60 }, 0), '≥ 60');
assert.strictEqual(lab.formatLimits({ target: 15, tl_low: 13, cl_low: 14, cl_high: 16, tl_high: 17 }, 1), '15 ±1/2');
assert.strictEqual(lab.formatLimits({ tl_low: 13, cl_low: 14, cl_high: 16, tl_high: 17 }, 1), '14 – 16 (13 – 17)');
assert.strictEqual(lab.formatLimits({ target: 3 }, 2), '');
assert.strictEqual(lab.formatValue('6.5', 2), '6.50');
assert.strictEqual(lab.formatValue(null, 2), '–');

// Far outside: the 2.13 % entry on a 6.5 % beer asks for confirmation
const mn = { target: 6.5, tl_low: 5.6, tl_high: 7.45 };
assert.strictEqual(lab.isFarOutside(2.13, mn), true);
assert.strictEqual(lab.isFarOutside(5.0, mn), false);   // out of spec, but plausible
assert.strictEqual(lab.isFarOutside(40, { target: 3, tl_high: 25 }), false);
assert.strictEqual(lab.isFarOutside(300, { target: 0, tl_high: 25 }), true);
assert.strictEqual(lab.isFarOutside(5, {}), false);

// FTR: share of judged results not out of spec
assert.strictEqual(lab.ftrPercent([{ verdict: 'in_spec' }, { verdict: 'warning' }, { verdict: 'out_of_spec' }, { verdict: 'no_value' }, { verdict: 'in_spec' }]), 75);
assert.strictEqual(lab.ftrPercent([{ verdict: 'no_spec' }]), null);

// Instruments come from the parameters, in the order of their first parameter
assert.deepStrictEqual(lab.labInstruments([
  { instrument: 'Haze', sort_order: 60 }, { instrument: 'Anton Paar', sort_order: 10 },
  { instrument: 'Anton Paar', sort_order: 70 }, { instrument: 'Swab ATP', sort_order: 500 }, { sort_order: 80 },
]), ['Anton Paar', 'Haze', 'Other', 'Swab ATP']);
assert.deepStrictEqual(lab.labInstruments([]), []);

// Status by tank: newest sample per group wins, one row per tank + batch
const rows = lab.statusByTank([
  { id: 1, sampled_at: '2026-12-20T10:00:00Z', batch_id: 7, batch_number: '26380', beer: 'Mooie Nel', stage: 'hbt', tank: 'HBT 14',
    results: [{ instrument: 'Anton Paar', verdict: 'out_of_spec' }, { instrument: 'CO₂ / O₂', verdict: 'in_spec' }] },
  { id: 2, sampled_at: '2026-12-22T10:00:00Z', batch_id: 7, batch_number: '26380', beer: 'Mooie Nel', stage: 'hbt', tank: 'HBT 14',
    results: [{ instrument: 'Anton Paar', verdict: 'in_spec' }, { instrument: 'Anton Paar', verdict: 'warning' }] },
  { id: 3, sampled_at: '2026-12-21T10:00:00Z', batch_id: 8, batch_number: '26392', beer: 'Jopen Pils', stage: 'cellar', tank: 'GLT27',
    results: [{ instrument: 'Anton Paar', verdict: 'no_value' }] },
  { id: 4, sampled_at: '2026-12-21T09:00:00Z', batch_id: 9, batch_number: '26399', beer: 'Witte Kruik', stage: 'cellar', tank: 'GLT3',
    results: [] },
]);
assert.deepStrictEqual(rows.map(r => r.tank), ['GLT3', 'GLT27', 'HBT 14']);   // natural order
const hbt = rows[2];
assert.strictEqual(hbt.groups['Anton Paar'].verdict, 'warning');    // newest sample: in spec + warning
assert.strictEqual(hbt.groups['Anton Paar'].sample_id, 2);
assert.strictEqual(hbt.groups['CO₂ / O₂'].verdict, 'in_spec');      // only in the older sample
assert.strictEqual(hbt.groups['CO₂ / O₂'].sample_id, 1);
assert.strictEqual(rows[1].groups['Anton Paar'].verdict, 'no_value');
assert.deepStrictEqual(rows[0].groups, {});

// Default analyses: parameters with an active rule at the stage
const rules = [{ parameter_id: 1, stage: 'hbt', is_active: true }, { parameter_id: 1, stage: 'hbt', is_active: true },
  { parameter_id: 2, stage: 'hbt', is_active: false }, { parameter_id: 3, stage: 'cellar', is_active: true }];
assert.deepStrictEqual(lab.defaultParameterIds(rules, 'hbt'), [1]);

// Lab requests
const now = new Date('2026-12-28T10:00:00Z');
assert.strictEqual(lab.labRequestState({ status: 'open', due_at: '2026-12-28T09:00:00Z' }, now), 'overdue');
assert.strictEqual(lab.labRequestState({ status: 'open', due_at: '2026-12-28T11:00:00Z' }, now), 'open');
assert.strictEqual(lab.labRequestState({ status: 'open', due_at: null }, now), 'open');
assert.strictEqual(lab.labRequestState({ status: 'taken', due_at: '2026-12-28T09:00:00Z' }, now), 'taken');
assert.strictEqual(lab.labDueText('2026-12-28T07:30:00Z', now), '2 h late');
assert.strictEqual(lab.labDueText('2026-12-28T09:40:00Z', now), '20 min late');
assert.strictEqual(lab.labDueText('2026-12-28T10:10:00Z', now), 'now');
assert.strictEqual(lab.labDueText('2026-12-28T11:00:00Z', now), 'in 1 h');
assert.strictEqual(lab.labDueText(null, now), 'no due time');
const sections = [
  { key: 'cellar', groups: [{ items: [{ id: 7 }, { id: 8 }] }] },
  { key: 'hbt', groups: [{ items: [{ id: 9 }, { id: 7, alsoIn: 'hbt' }] }] },
];
const reqs = [
  { id: 1, batch_id: 7, status: 'open', due_at: '2026-12-28T12:00:00Z' },
  { id: 2, batch_id: 7, status: 'open', due_at: '2026-12-28T08:00:00Z' },
  { id: 3, batch_id: 9, status: 'open', due_at: null, created_at: '2026-12-27T08:00:00Z' },
  { id: 4, batch_id: 8, status: 'taken', due_at: '2026-12-28T08:00:00Z' },
  { id: 5, batch_id: 99, status: 'open', due_at: null },
];
const bySec = lab.labRequestsBySection(sections, reqs, now);
assert.deepStrictEqual(bySec.get('cellar').requests.map(r => r.id), [2, 1]);   // due first, oldest first
assert.strictEqual(bySec.get('cellar').overdue, 1);
assert.deepStrictEqual(bySec.get('hbt').requests.map(r => r.id), [3]);          // batch 7 only "also" in HBT
assert.strictEqual(bySec.get('hbt').overdue, 0);

// Rule condition text
const pname = (id) => ({ 1: 'alcohol' })[id];
assert.strictEqual(lab.ruleCondition({ band_parameter_id: 1, band_from: 1.2, band_to: 5.59 }, pname), 'alcohol 1.2 – 5.59');
assert.strictEqual(lab.ruleCondition({ band_parameter_id: 1, band_from: 5.6, band_to: null }, pname), 'alcohol ≥ 5.6');
assert.strictEqual(lab.ruleCondition({ band_parameter_id: 1, band_from: null, band_to: 29.99 }, pname), 'alcohol ≤ 29.99');
assert.strictEqual(lab.ruleCondition({ beer_group: 1, package_type: 'can' }, pname), 'group 1 · can');
assert.strictEqual(lab.ruleCondition({}, pname), '');

assert.strictEqual(lab.labStageLabel('end_product'), 'End product');
console.log('lab.test.js: ok');
