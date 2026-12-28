// node tests/fermentation-log.test.js  (dates are local time, as in the browser)
const assert = require('assert');
const f = require('../fermentation-log.js');

const T0 = new Date(2026, 8, 28, 14, 0).toISOString();          // 28-09 14:00
const at = (d, h, m = 0) => new Date(2026, 8, d, h, m).toISOString();

// Time 0: the batch value wins, else the end of the last brew
assert.strictEqual(f.effectiveTimeZero({ time_zero: T0 }, { last_brew_ended_at: at(27, 9) }), T0);
assert.strictEqual(f.effectiveTimeZero({ time_zero: null }, { last_brew_ended_at: T0 }), T0);
assert.strictEqual(f.effectiveTimeZero({}, null), null);
// Time 0 measurement only once brewing is complete (26358: made after brew 5 of 8)
const brew = (n, ended) => ({ brew_number: n, brewing_ended_at: ended ? at(27, 9) : null });
assert.strictEqual(f.brewingComplete([brew(1, true), brew(2, true)], 3), false);           // brew 3 not started
assert.strictEqual(f.brewingComplete([brew(1, true), brew(2, true), brew(3, false)], 3), false);   // brew 3 still running
assert.strictEqual(f.brewingComplete([brew(1, true), brew(2, true), brew(3, true)], 3), true);
assert.strictEqual(f.brewingComplete([brew(1, true), brew(2, true)], 1.5), true);           // 1.5 brews planned = 2
assert.strictEqual(f.brewingComplete([], 3), true);                                        // split batch, no brews
assert.ok(f.isTimeZeroEntry({ comment: 'Time 0 · GLT total 192.7 hl' }) && f.isTimeZeroEntry({ comment: 'Time 0' }));
assert.ok(!f.isTimeZeroEntry({ comment: 'last brew' }) && !f.isTimeZeroEntry({ comment: null }));
// split batch: batch_stages.time_zero = the first incoming transfer
assert.strictEqual(f.effectiveTimeZero({ time_zero: null }, { time_zero: T0, last_brew_ended_at: null }), T0);
assert.strictEqual(f.daysSince(at(29, 8), T0), 0.8);
assert.strictEqual(f.daysSince(null, T0), null);

// Log lines: decrease, hours, gap days (mockup: 2 → 5 October has 2 gaps)
const entries = [
  { id: 3, measured_at: at(30, 8), extract: '10.2' },
  { id: 1, measured_at: T0, extract: 15.0 },
  { id: 2, measured_at: at(29, 8), extract: 13.1 },
  { id: 4, measured_at: new Date(2026, 9, 3, 8).toISOString(), extract: null },
];
const lines = f.logLines(entries, T0);
assert.deepStrictEqual(lines.map((l) => l.kind), ['entry', 'entry', 'entry', 'gap', 'gap', 'entry']);
assert.deepStrictEqual(lines.filter((l) => l.kind === 'entry').map((l) => l.entry.id), [1, 2, 3, 4]);
assert.strictEqual(lines[1].decrease, 1.9);
assert.strictEqual(lines[1].hours, 18);
assert.strictEqual(lines[0].decrease, null);
assert.strictEqual(lines[0].hours, null);
assert.strictEqual(lines[3].date, '2026-10-01');
assert.strictEqual(lines[3].days, 2.8);
assert.strictEqual(lines[5].decrease, null);             // no extract on that entry
assert.deepStrictEqual(f.logLines([], T0), []);

// Plan progress: n-th occurrence of a tag ticks off the n-th step with that tag
const steps = [
  { id: 11, sort_order: 10, tag_id: 1, title: 'Dry warm' },
  { id: 12, sort_order: 20, tag_id: 2, title: 'Cooling to 16 °C' },
  { id: 13, sort_order: 30, tag_id: 3, title: 'Dryhopping @16 °C' },
  { id: 14, sort_order: 40, tag_id: 2, title: 'Cooling to 0 °C' },
  { id: 15, sort_order: 50, tag_id: 4, title: 'Anton Paar sample' },
];
const log = [{ id: 1, measured_at: at(30, 8) }, { id: 2, measured_at: at(29, 8) }, { id: 3, measured_at: new Date(2026, 9, 6, 8).toISOString() }];
const p = f.planProgress(steps, log, [{ entry_id: 1, tag_id: 2 }, { entry_id: 3, tag_id: 2 }, { entry_id: 2, tag_id: 1 }]);
assert.deepStrictEqual(p.rows.map((r) => (r.doneBy ? r.doneBy.id : r.isNext ? 'next' : '-')), [2, 1, 'next', 3, '-']);
assert.strictEqual(p.done, 3);
assert.strictEqual(p.total, 5);
assert.deepStrictEqual(f.planProgress(steps, [], []).rows.map((r) => r.isNext), [true, false, false, false, false]);

// A tag that names a step ticks off that step; the other tags take the open steps in order
const adds = [
  { id: 21, sort_order: 10, tag_id: 8, title: 'Addition · Bevasil' },
  { id: 22, sort_order: 20, tag_id: 8, title: 'Addition · Super F' },
  { id: 23, sort_order: 30, tag_id: 8, title: 'Addition · Lactic Acid' },
];
const day = [{ id: 1, measured_at: at(30, 8) }, { id: 2, measured_at: at(30, 9) }];
const chosen = f.planProgress(adds, day, [{ id: 101, entry_id: 1, tag_id: 8, batch_cellar_step_id: 22 }, { id: 102, entry_id: 2, tag_id: 8 }]);
assert.deepStrictEqual(chosen.rows.map((r) => (r.doneBy ? r.doneBy.id : r.isNext ? 'next' : '-')), [2, 1, 'next']);
assert.strictEqual(chosen.stepOfTag.get(101).title, 'Addition · Super F');
assert.strictEqual(chosen.stepOfTag.get(102).title, 'Addition · Bevasil');
assert.strictEqual(chosen.done, 2);
assert.deepStrictEqual(f.openStepsForTag(adds, day, [{ id: 101, entry_id: 1, tag_id: 8, batch_cellar_step_id: 22 }], 8).map((s) => s.id), [21, 23]);
// a tag naming a step that is not in the plan (any more) counts as a free tag
assert.strictEqual(f.planProgress(adds, day, [{ id: 103, entry_id: 1, tag_id: 8, batch_cellar_step_id: 999 }]).rows[0].doneBy.id, 1);

// ADF and theoretical ABV: first and last extract in the log
const a = f.attenuation([{ id: 1, measured_at: T0, extract: 15 }, { id: 2, measured_at: at(30, 8), extract: null }, { id: 3, measured_at: at(29, 8), extract: '3,0' }]);
assert.strictEqual(a.adf.toFixed(1), '80.0');
assert.strictEqual(a.abv.toFixed(2), '6.40');
assert.deepStrictEqual(f.attenuation([{ id: 1, measured_at: T0, extract: 15 }]), { adf: null, abv: null });

// When
assert.strictEqual(f.stepWhen({ trigger_type: 'extract', trigger_value: 5, trigger_tol: 0.5, planned_day: 3 }, null, T0), 'at 5 °P (±0.5) · ~day 3 (01-10)');
assert.strictEqual(f.stepWhen({ trigger_type: 'day', planned_day: 10 }, null, T0), 'day 10 from Time 0 (08-10)');
assert.strictEqual(f.stepWhen({ trigger_type: 'day', planned_day: 10 }, null, null), 'day 10 from Time 0');
assert.strictEqual(f.stepWhen({ trigger_type: 'after_previous' }, { title: 'Cooling to 16 °C' }, T0), 'after cooling to 16 °C');
assert.strictEqual(f.stepWhen({ trigger_type: 'after_previous' }, null, T0), 'during fermentation');

// Calculators (mockup Calculators.dc.html)
assert.deepStrictEqual(f.nagardoDose('8000', '2,5'), { weightG: 20, waterL: 2 });
const alg = f.alginateDose(8000, 0.4);
assert.strictEqual(alg.preL, 32);
assert.strictEqual(alg.alginateG, 640);
assert.strictEqual(alg.waterL, 32);
assert.strictEqual(f.nagardoDose('', 2), null);

// Steps added on the batch (Jaap, 28-12)
const batchLines = [{ id: 1, recipe_ingredient_id: 98 }, { id: 2, recipe_ingredient_id: null }, { id: 3, recipe_ingredient_id: 99 }];
assert.deepStrictEqual(f.stepLines({ recipe_ingredient_ids: [98], batch_ingredient_ids: [2] }, batchLines).map((r) => r.id), [1, 2]);
assert.deepStrictEqual(f.stepLines({ recipe_ingredient_ids: [], batch_ingredient_ids: [] }, batchLines), []);
assert.deepStrictEqual(f.stepLines(null, batchLines), []);
const plan = [{ id: 10, sort_order: 10 }, { id: 11, sort_order: 20 }, { id: 12, sort_order: 21 }];
assert.deepStrictEqual(f.insertStepOrder(plan, null), { sortOrder: 31, shift: [] });
assert.deepStrictEqual(f.insertStepOrder([], null), { sortOrder: 10, shift: [] });
assert.deepStrictEqual(f.insertStepOrder(plan, 10), { sortOrder: 15, shift: [] });
assert.deepStrictEqual(f.insertStepOrder(plan, 12), { sortOrder: 31, shift: [] });
assert.deepStrictEqual(f.insertStepOrder(plan, 11), { sortOrder: 30, shift: [{ id: 12, sort_order: 41 }] });
const rmSteps = [{ id: 10, sort_order: 10, tag_id: 1 }, { id: 11, sort_order: 20, tag_id: 1 }];
const rmEntries = [{ id: 1, measured_at: T0 }];
assert.ok(!f.stepRemovable(rmSteps[0], rmEntries, [{ id: 5, entry_id: 1, tag_id: 1, batch_cellar_step_id: null }], rmSteps));
assert.ok(f.stepRemovable(rmSteps[1], rmEntries, [{ id: 5, entry_id: 1, tag_id: 1, batch_cellar_step_id: null }], rmSteps));
assert.ok(!f.stepRemovable(rmSteps[1], rmEntries, [{ id: 5, entry_id: 1, tag_id: 1, batch_cellar_step_id: 11 }], rmSteps));

// One Cooling tag with a temperature (Jaap, 28-12)
assert.strictEqual(f.stepTemperature({ title: 'Cooling to 16 °C' }), 16);
assert.strictEqual(f.stepTemperature({ title: 'Cool to 4 C' }), 4);
assert.strictEqual(f.stepTemperature({ title: 'Cooling to -1 °C' }), -1);
assert.strictEqual(f.stepTemperature({ title: 'Cooling to 0,5 °C' }), 0.5);
assert.strictEqual(f.stepTemperature({ title: 'Cooling to lagering temperature' }), null);
assert.strictEqual(f.stepTemperature({ title: 'Dryhopping @12 °C' }), 12);
const cools = [{ id: 1, title: 'Cooling to 16 °C' }, { id: 2, title: 'Cooling to lagering temperature' }, { id: 3, title: 'Cooling to 2 °C' }];
assert.strictEqual(f.coolingStepFor(cools, 2).id, 3);
assert.strictEqual(f.coolingStepFor(cools, '16').id, 1);
assert.strictEqual(f.coolingStepFor(cools, 0).id, 2);          // no match: the step without a temperature
assert.strictEqual(f.coolingStepFor([cools[0]], 0), null);      // no match and none without a temperature
assert.strictEqual(f.coolingStepFor(cools, ''), null);

// Nano Flavor (Excel "Nano calculations", Jaap 28-12)
assert.ok(Math.abs(f.nanoVolumeRemoved(4.5, 9.5, 6.8) - 3.2132352941176467) < 1e-12);   // Excel C18
assert.ok(Math.abs(f.nanoVolumeRemoved(3, 80, 7.5) - 48) < 1e-12);
assert.strictEqual(f.nanoVolumeRemoved('', 80, 7.5), null);
assert.strictEqual(f.nanoVolumeRemoved(3, 80, 0), null);
{
  const readings = [{ ogw_added_hl: 0, alcohol_pct: 6.4 }, { ogw_added_hl: 20, alcohol_pct: 4.1 }, { ogw_added_hl: 40, alcohol_pct: 2.6 }, { ogw_added_hl: 60, alcohol_pct: 1.7 }];
  // reference: LINEST(LN(y), x) by hand
  const xs = [0, 20, 40, 60], ys = [6.4, 4.1, 2.6, 1.7].map(Math.log);
  const mx = 30, my = ys.reduce((a, b) => a + b) / 4;
  const k = xs.reduce((a, x, i) => a + (x - mx) * (ys[i] - my), 0) / xs.reduce((a, x) => a + (x - mx) ** 2, 0);
  const b = my - k * mx, total = Math.log(0.5 / Math.exp(b)) / k;
  const d = f.nanoDialysis({ readings, targetAlcohol: 0.5, ogwAddedHl: 62, permeateFlowHlH: 12, now: '2026-12-28T10:00:00Z' });
  assert.ok(Math.abs(d.slope - k) < 1e-12 && Math.abs(d.totalHl - total) < 1e-9);
  assert.ok(Math.abs(d.remainingHl - (total - 62)) < 1e-9);
  assert.ok(Math.abs(d.hours - (total - 62) / 12) < 1e-9);
  assert.strictEqual(d.finish.toISOString(), new Date(Date.parse('2026-12-28T10:00:00Z') + d.hours * 3600000).toISOString());
  assert.strictEqual(d.currentAlcohol, 1.7);
  assert.strictEqual(d.reached, false);
  // without OGW added: the highest reading
  assert.ok(Math.abs(f.nanoDialysis({ readings, targetAlcohol: 0.5 }).remainingHl - (total - 60)) < 1e-9);
  // one reading: no estimate
  const one = f.nanoDialysis({ readings: readings.slice(0, 1), targetAlcohol: 0.5 });
  assert.strictEqual(one.totalHl, null); assert.strictEqual(one.currentAlcohol, 6.4);
  // reached
  assert.strictEqual(f.nanoDialysis({ readings: [{ ogw_added_hl: 0, alcohol_pct: 0.4 }], targetAlcohol: 0.5 }).reached, true);
  // rising alcohol: no estimate
  assert.strictEqual(f.nanoDialysis({ readings: [{ ogw_added_hl: 0, alcohol_pct: 1 }, { ogw_added_hl: 5, alcohol_pct: 2 }], targetAlcohol: 0.5 }).totalHl, null);
}

console.log('fermentation-log: all tests passed');
