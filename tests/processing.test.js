// node tests/processing.test.js
const assert = require('assert');
const p = require('../processing.js');

// Duration
assert.strictEqual(p.durationMinutes('07:30', '09:50'), 140);
assert.strictEqual(p.durationText(140), '2h 20m');
assert.strictEqual(p.durationMinutes('22:30', '01:10'), 160);     // past midnight
assert.strictEqual(p.durationMinutes('07:30:00', null), null);
assert.strictEqual(p.durationText(null), '—');

// HBT end value = last reading by sort_order
assert.strictEqual(p.hbtEnd([{ id: 3, sort_order: 2, level_hl: 25 }, { id: 9, sort_order: 3, level_hl: 40.5 }, { id: 1, sort_order: 1, level_hl: 10 }]).level_hl, 40.5);
assert.strictEqual(p.hbtEnd([]), null);
assert.strictEqual(p.hbtEnd([{ id: 1, sort_order: 1, level_hl: 10 }, { id: 2, sort_order: 2, level_hl: null }]).level_hl, 10);   // new empty row

// CO2 spec per target from recipe_specs (bottle 5.5 ±0, can 5.0 ±0.2, keg 4.7 ±0.3; tolerances are text)
const pack = { co2_bottle: 5.5, co2_bottle_tol: '-', co2_can: 5, co2_can_tol: '0.2', co2_keg: 4.7, co2_keg_tol: '0.3' };
assert.deepStrictEqual(p.co2Spec(pack, 'bottle'), { spec: 5.5, tol: 0 });
assert.deepStrictEqual(p.co2Spec(pack, 'can'), { spec: 5, tol: 0.2 });
assert.deepStrictEqual(p.co2Spec(pack, 'keg'), { spec: 4.7, tol: 0.3 });
assert.deepStrictEqual(p.co2Spec(pack, 'tank'), { spec: 4.7, tol: 0.3 });   // tank beer: keg spec
assert.strictEqual(p.co2Spec(pack, null), null);
assert.strictEqual(p.co2Spec({}, 'keg'), null);
assert.strictEqual(p.co2Status('5.5', p.co2Spec(pack, 'bottle')), 'OK');
assert.strictEqual(p.co2Status(5.3, p.co2Spec(pack, 'can')), 'High');
assert.strictEqual(p.co2Status(5.4, p.co2Spec(pack, 'bottle')), 'Low');
assert.strictEqual(p.co2Status(5.0, p.co2Spec(pack, 'keg')), 'OK');
assert.strictEqual(p.co2Status(5.1, p.co2Spec(pack, 'keg')), 'High');
assert.strictEqual(p.co2Status('', p.co2Spec(pack, 'keg')), null);

// O2, turbidity, PU
assert.strictEqual(p.o2High(50), true);
assert.strictEqual(p.o2High('49'), false);
assert.strictEqual(p.o2High(null), false);
assert.strictEqual(p.turbidityHigh(16, 15), true);
assert.strictEqual(p.turbidityHigh(15, 15), false);
assert.strictEqual(p.turbidityHigh(16, null), false);
assert.strictEqual(p.puOutOfSpec(18, 15, '2'), true);
assert.strictEqual(p.puOutOfSpec(16, 15, 2), false);

// Minimum maturation
const m = p.maturation('2026-10-01T08:00:00Z', 5, new Date('2026-10-08T15:12:00Z'));
assert.strictEqual(m.days.toFixed(1), '7.3');
assert.strictEqual(m.ok, true);
assert.strictEqual(p.maturation('2026-10-06T08:00:00Z', 5, new Date('2026-10-08T08:00:00Z')).ok, false);
assert.strictEqual(p.maturation(null, 5).ok, null);

// Cellar loss (mockup: 80.0 hl in GLT − 3.0 hl split − 75.5 hl in HBTs = 1.5 hl)
const loss = p.cellarLoss({ gltVolumeHl: 80, hbtTankIds: [12, 14], hbtEndTotalHl: 75.5,
  transfers: [{ from_tank_id: 7, volume_hl: 3 }, { from_tank_id: 14, volume_hl: 2 }] });
assert.strictEqual(loss.splitsHl, 3);
assert.strictEqual(loss.lossHl.toFixed(1), '1.5');
assert.strictEqual(loss.negative, false);
assert.strictEqual(p.cellarLoss({ gltVolumeHl: 70, hbtEndTotalHl: 75.5 }).negative, true);
assert.strictEqual(p.cellarLoss({ gltVolumeHl: null, hbtEndTotalHl: 10 }).lossHl, null);
// beer in from splits counts with the GLT volume; a split batch has no GLT volume
assert.strictEqual(p.cellarLoss({ gltVolumeHl: 80, incomingHl: 20, hbtEndTotalHl: 98 }).lossHl, 2);
assert.strictEqual(p.cellarLoss({ gltVolumeHl: null, incomingHl: '25.5', hbtEndTotalHl: 25 }).lossHl, 0.5);

// Day an HBT was filled: first processing date of its readings' sessions, else the row's day
const sess = [{ id: 1, processing_date: '2026-10-14' }, { id: 2, processing_date: '2026-10-01' }];
const rd = [{ batch_hbt_id: 5, processing_session_id: 1 }, { batch_hbt_id: 5, processing_session_id: 2 }, { batch_hbt_id: 6, processing_session_id: null }];
assert.strictEqual(p.hbtFilledOn({ id: 5 }, rd, sess), '2026-10-01');
assert.strictEqual(p.hbtFilledOn({ id: 6, created_at: '2026-10-20T08:00:00Z' }, rd, sess), '2026-10-20');
assert.strictEqual(p.hbtFilledOn({ id: 7 }, rd, sess), null);



// E-mail summary (wishlist #30): the content of the Excel sheet "Verwerking", in the app's look
{
  const sum = p.processingSummary({
    batchNumber: '26311', beerName: 'Mooie Nel', risk: 'Standard',
    specs: { turbidity: 15, pu: 15, puTol: 2, o2Max: 50, co2Bottle: 5.5, co2BottleTol: 0.1, co2Can: 5, co2CanTol: 0.2, co2Keg: 4.7, co2KegTol: 0.1 },
    lagering: { startDate: '02-10-2026', days: 27 },
    sessions: [{ number: 1, date: '29-10-2026', start: '11:25', end: null, duration: '—', operatorStart: 'SB', operatorEnd: 'EP', tank: 'LT63',
      outlet: 'Standpipe', discharges: 1, interval: 10, centrifugeIn: { time: null, o2: null, co2: null }, centrifugeOut: { time: '11:40', o2: 12, co2: 5.1 }, startFlow: 30, startTurbidity: 8 }],
    comments: [{ time: '12:10', text: 'Bypass <closed>', by: 'SB' }], tasting: { result: null, comment: null },
    hbts: [{ name: 'HBT18', formats: 'Can', readings: [{ hl: 25, o2: 20, co2: 5.07, target: 'Can', flow: 30, turbidity: 8 }, { hl: 73, o2: 15, co2: 4.9, target: 'Can' }],
      end: { hl: 120, o2: 9, co2: 5 }, avgO2: null, avgPu: null, avgTurbidity: null, avgFlow: null }],
    totalEndHl: 120, cellarLossHl: 3.5, gltEmpty: false,
  });
  assert.strictEqual(sum.subject, 'Processing 26311 Mooie Nel');
  assert.ok(sum.text.includes('LAGERING') && sum.text.includes('Start 02-10-2026 · 27 days') && !sum.text.includes('O.G.'));
  assert.ok(sum.text.includes('CO2 bottle 5.5 g/l ±0.1 · CO2 can 5 g/l ±0.2 · CO2 keg 4.7 g/l ±0.1'));
  assert.ok(sum.html.includes('5 g/l ±0.2'));
  assert.ok(sum.text.includes('From LT63 (Standpipe) · discharges 1 every 10 min'));
  assert.ok(sum.text.includes('HBT18: 25 hl · 20 ppb · 5.07 g/l · Can · 30 hl/h · 8 EBC'));
  assert.ok(sum.text.includes('End value HBT18: 120 hl · O2 9 ppb · CO2 5 g/l'));
  assert.ok(sum.text.includes('Total end volume 120 hl · cellar loss 3.5 hl · GLT empty? No'));
  ['Processing · 26311 · Mooie Nel', '>Specifications<', '>Lagering<', '>Processing session 1<', '>Comments &amp; tasting<', '>Bright beer tanks (HBT)<', '>Total measured volumes<']
    .forEach((x) => assert.ok(sum.html.includes(x), x));
  assert.ok(sum.html.includes('Bypass &lt;closed&gt;') && !sum.html.includes('<closed>'));
  // Outlook keeps tables only: no styled divs in the html
  assert.ok(!/<div/.test(sum.html) && sum.html.startsWith('<table'));
  const empty = p.processingSummary({ batchNumber: '1', beerName: '', sessions: [], hbts: [], comments: [] });
  assert.strictEqual(empty.subject, 'Processing 1');
  assert.ok(empty.text.includes('TASTING: —') && empty.html.includes('No HBT readings yet.'));
  // Colours: green card heads like the Processing page; nothing red without flags
  assert.ok(sum.html.includes('bgcolor="#33473a"') && !sum.html.includes('#f8dcd3'));
  // Out-of-spec flags (the page's red cells) turn exactly those values red
  const flagged = p.processingSummary({ batchNumber: '2', sessions: [], comments: [], tasting: { result: 'no_go' },
    hbts: [{ name: 'HBT1', readings: [{ hl: 10, o2: 64, co2: 4.9, o2Bad: true }], end: { hl: 10, o2: 64, co2: 4.9, o2Bad: true } }],
    totalEndHl: 10, cellarLossHl: -1.2, cellarLossNegative: true });
  assert.strictEqual((flagged.html.match(/bgcolor="#f8dcd3"/g) || []).length, 3);   // reading O2, end O2, cellar loss
  assert.ok(flagged.html.includes('More out than in') && flagged.html.includes('background:#a3492f'));
}

// transport tank (11-12-2026)
{
  assert.strictEqual(p.isTransportTank({ id: 53, transport_article_id: 20 }), true);
  assert.strictEqual(p.isTransportTank({ id: 1, transport_article_id: null }), false);
  assert.strictEqual(p.isTransportTank({ id: 1 }), false);
  assert.strictEqual(p.isTransportTank(null), false);
  const F = [{ code: 'bottle' }, { code: 'can' }, { code: 'keg' }, { code: 'tank' }];
  assert.deepStrictEqual(p.hbtFormatChoices(F, ['keg']).map((f) => f.code), ['bottle', 'can', 'keg']);
  assert.deepStrictEqual(p.hbtFormatChoices(F, []).map((f) => f.code), ['bottle', 'can', 'keg']);
  assert.deepStrictEqual(p.hbtFormatChoices(F, ['tank']).map((f) => f.code), ['bottle', 'can', 'keg', 'tank']);   // older fill keeps it
}

// HBT calculators (Jaap, 15-12): ratio from the batch line, Nagardo on the end value
{
  const names = { 1: 'Nagardo', 2: 'Alginate 2% solution', 3: 'Super F' };
  const lines = [{ addition_type: 'cellar_addition', ingredient_id: 3, quantity: 100, unit: 'ml/hl' },
    { addition_type: 'cellar_addition', ingredient_id: 1, quantity: '13.5', unit: 'mg/l' },
    { addition_type: 'cellar_addition', ingredient_id: 2, quantity: 0.4, unit: 'l/hl' }];
  assert.deepStrictEqual(p.hbtCalcRatio(lines, names, 'nagardo'), { ratio: 13.5, unit: 'mg/l' });
  assert.deepStrictEqual(p.hbtCalcRatio(lines, names, 'alginate'), { ratio: 0.4, unit: 'l/hl' });
  assert.strictEqual(p.hbtCalcRatio([{ ...lines[1], is_removed: true }], names, 'nagardo'), null);
  // 110.3 hl × 13.5 ppm = 11030 l × 13.5 / 1000 = 148.9 g in 14.9 l water
  const n = p.hbtNagardo(110.3, 13.5);
  assert.strictEqual(n.volumeL, 11030);
  assert.strictEqual(n.weightG.toFixed(1), '148.9');
  assert.strictEqual(n.waterL.toFixed(2), '14.89');
  assert.strictEqual(p.hbtNagardo(null, 13.5), null);
  // PGA on an estimated 120 hl at 0.4 l/hl: 48 l pre-solution, 960 g alginate
  assert.deepStrictEqual(p.hbtAlginate(120, 0.4), { preL: 48, alginateG: 960, waterL: 48 });
  assert.strictEqual(p.hbtAlginate('', 0.4), null);
  // status: open → checked (two signatures saved, orange) → weighed (lab, green)
  assert.strictEqual(p.nagardoStatus({}), 'open');
  assert.strictEqual(p.nagardoStatus({ nagardo_checked_at: 'x' }), 'checked');
  assert.strictEqual(p.nagardoStatus({ nagardo_checked_at: 'x', nagardo_weighed_at: 'y' }), 'weighed');
  const checked = { nagardo_checked_at: 'x', nagardo_volume_l: 11030, nagardo_ppm: 13.5 };
  assert.strictEqual(p.nagardoCheckStale(checked, 110.3, 13.5), false);
  assert.strictEqual(p.nagardoCheckStale(checked, 112, 13.5), true);     // end value changed after the check
  assert.strictEqual(p.nagardoCheckStale(checked, 110.3, 14), true);     // ratio changed on the Overview
  assert.strictEqual(p.nagardoCheckStale({}, 112, 13.5), false);
  // PGA / alginate: open until marked done (green), no sign-off
  assert.strictEqual(p.alginateStatus({}), 'open');
  assert.strictEqual(p.alginateStatus({ alginate_done_at: 'x' }), 'done');
}

console.log('processing: all tests passed');
