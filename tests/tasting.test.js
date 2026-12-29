// node tests/tasting.test.js
const assert = require('assert');
const t = require('../tasting.js');
const { COLOR_STOPS } = require('../beer-color.js');

// Weeks and dates (Amsterdam day, also just after midnight)
assert.strictEqual(t.tastingWeekStart('2026-12-27'), '2026-12-21');
assert.strictEqual(t.tastingWeekStart('2026-12-28'), '2026-12-28');
assert.strictEqual(t.tastingAddDays('2026-12-31', 1), '2027-01-01');
assert.strictEqual(t.tastingToday(new Date('2026-12-28T23:30:00Z')), '2026-12-29');
const test = { opens_on: '2026-12-21', closes_on: '2026-12-28', closed_at: null };
assert.strictEqual(t.tastingTestState(test, '2026-12-28'), 'open');
assert.strictEqual(t.tastingTestState(test, '2026-12-29'), 'closed');
assert.strictEqual(t.tastingTestState(test, '2026-12-20'), 'planned');
assert.strictEqual(t.tastingTestState({ ...test, closed_at: 'x' }, '2026-12-22'), 'closed');
assert.strictEqual(t.tastingTestName({ name: 'Weekly core beer' }, { week: 52, year: 2026 }), 'Core beer week 52 2026');
assert.strictEqual(t.tastingTestName({ name: 'Complaint' }, null), 'Complaint');

// Sample texts
const can = { beer_name: 'Non IPA', batch_number: '26394', tank_code: 'HBT16', package_format: 'can', filled_on: '2026-12-22' };
assert.strictEqual(t.sampleLine(can), 'Batch 26394/16 · Can · filled 22 Dec');
assert.strictEqual(t.sampleLine({ ...can, tank_code: null, filled_on: null }), 'Batch 26394 · Can');
assert.strictEqual(t.sampleTitle({ number: 2, sample_code: '5' }), 'Sample 5');
assert.strictEqual(t.sampleLine({ number: 2 }), 'Blind sample');
assert.deepStrictEqual(['Triple To The Tropics', 'Playground', '', '// Één Twee', 'Jopen // Mooie Nel'].map(t.beerInitials), ['TT', 'PL', '?', 'ÉT', 'MN']);

// Proposal: beers with a complete taste description, one HBT per batch and package
const row = (batch_id, tank_id, package_format, has_target = true) => ({ batch_id, tank_id, package_format, has_target });
const rows = [row(1, 15, 'can'), row(1, 17, 'can'), row(1, 15, 'bottle'), row(2, 11, 'can', false)];
assert.deepStrictEqual(t.proposedSampleKeys(rows, 'true_to_brand'), ['1|15|can|', '1|15|bottle|']);
assert.deepStrictEqual(t.proposedSampleKeys(rows, 'hedonic'), []);
// Filled on Friday and Monday: two samples, each with its own tick
const filled = (week_start) => ({ batch_id: 1, batch_number: '26001', tank_id: 17, tank_code: 'HBT17', package_format: 'can', week_start });
assert.notStrictEqual(t.filledSampleKey(filled('2026-11-23')), t.filledSampleKey(filled('2026-11-30')));
const inSession = (filled_on) => ['2026-11-23', '2026-11-30'].map((w) => t.isInSession(filled(w), [{ ...filled(), filled_on }]));
assert.deepStrictEqual(inSession('2026-11-27'), [true, false]);
assert.deepStrictEqual(inSession(null), [true, true]);

// A beer we did not brew
assert.strictEqual(t.sampleLine({ beer_name: 'X // Y', is_guest: true, sample_code: null }), 'Not brewed by us');
assert.strictEqual(t.sampleLine({ beer_name: 'X // Y', is_guest: true, sample_code: '2' }), 'Not brewed by us · sample 2');
assert.deepStrictEqual([{ batch_number: '1', tank_code: 'HBT2' }, { sample_code: '3' }, { sample_code: null }].map(t.sampleShort), ['1/2', 'Sample 3', 'Not brewed by us']);
assert.deepStrictEqual(t.splitBeerName({ beer_name: 'Jopen // Mooie Nel', brewery: 'Z' }), { brewery: 'Jopen', beer: 'Mooie Nel' });
assert.deepStrictEqual(t.splitBeerName({ beer_name: 'Test 1', brewery: 'Jopen' }), { brewery: 'Jopen', beer: 'Test 1' });

// Complete or not
const r = t.emptyRating();
assert.strictEqual(t.ratingMissing('hedonic', r), 'Choose a score');
r.aspects = { visual: { is_true_to_brand: true }, aroma: { is_true_to_brand: false }, taste: { is_true_to_brand: true }, mouthfeel: { score: 5 } };
assert.strictEqual(t.ratingMissing('true_to_brand', r), 'Answer yes or no for: mouthfeel, overall');
r.aspects.mouthfeel.is_true_to_brand = r.aspects.overall = { is_true_to_brand: true };
r.aspects.mouthfeel = { is_true_to_brand: true };
assert.strictEqual(t.ratingMissing('true_to_brand', r), '');
assert.notStrictEqual(t.ratingMissing('description', t.emptyRating()), '');

// Aromas
const a = (id, parent_id, name, extra = {}) => ({ id, parent_id, name, is_compound: false, is_active: true, sort_order: id, ...extra });
const list = [a(1, null, 'Fruity'), a(2, 1, 'Tropical'), a(3, 2, 'Banana'), a(4, 1, 'Citrus', { sort_order: 0 }), a(5, 2, 'Old', { is_active: false }),
  a(6, null, 'Chemical', { is_compound: true }), a(7, 6, 'Isoamyl Acetate', { is_compound: true })];
const tree = t.buildAromaTree(list);
assert.deepStrictEqual(tree.map((n) => n.name), ['Fruity', 'Chemical']);
assert.deepStrictEqual(tree[0].subs.map((n) => n.name), ['Citrus', 'Tropical']);
assert.strictEqual(tree[0].subs[1].subs.length, 1);
assert.strictEqual(t.buildAromaTree(list, true)[0].subs[1].subs.length, 2);
assert.deepStrictEqual(t.recipeFlavorTree(list), [{ name: 'Fruity', subs: [{ name: 'Citrus' }, { name: 'Tropical', subs: [{ name: 'Banana' }] }] }]);
const smells = t.compoundAromas(list, [{ compound_id: 7, aroma_id: 3 }]);
assert.deepStrictEqual(t.searchAromas(tree, smells, 'bana').map((n) => n.name), ['Banana', 'Isoamyl Acetate']);
assert.deepStrictEqual(t.searchAromas(tree, smells, ' '), []);

// Results; an excluded rating never counts
const ttb = (ok, score, is_excluded = false) => ({ is_excluded, aspects: { aroma: { is_true_to_brand: ok, score } } });
const aroma = t.trueToBrandSummary([ttb(true, 8), ttb(false, 4), ttb(true, null), ttb(false, 1, true)]).find((x) => x.code === 'aroma');
assert.deepStrictEqual([aroma.yes, aroma.answered, aroma.score], [2, 3, 6]);
const hed = t.hedonicSummary([7, 7, 4].map((score) => ({ aspects: { overall: { score } } })));
assert.deepStrictEqual([hed.mean, hed.n, hed.counts[6], hed.counts[3]], [6, 3, 2, 1]);
assert.strictEqual(t.hedonicSummary([]).mean, null);
assert.strictEqual(t.tastingMedian([1, 4]), 1);

const attributes = [{ code: 'color', category: 'visual', name: 'Color', levels: null }, { code: 'haze', category: 'visual', name: 'Haze', levels: ['Clear', 'Low', 'Moderate', 'Heavy'] },
  { code: 'sweet', category: 'taste', name: 'Sweet', levels: ['None', 'Low', 'Medium', 'High'] }, { code: 'salty', category: 'taste', name: 'Salty', levels: ['None', 'Low', 'Medium', 'High'] }];
const d = (haze, names) => ({ aspects: {}, attributes: { color: 9, haze, sweet: 3, salty: 1 }, aromas: names.map((name) => ({ name })) });
const s = t.descriptionSummary([d(3, ['Orange', 'Citrus']), d(3, ['Orange']), d(1, ['Rose'])], attributes, COLOR_STOPS);
assert.deepStrictEqual(s.profile, { visual: 'Amber color, moderate haze.', aroma: 'Orange.', taste: 'Medium sweet.', mouthfeel: '' });
assert.deepStrictEqual(s.aromas[0], { name: 'Orange', count: 2, intensity: null });
const strong = (list) => ({ aspects: {}, attributes: {}, aromas: list.map(([name, intensity]) => ({ name, intensity })) });
assert.deepStrictEqual(t.descriptionSummary([strong([['Mango', 8], ['Rose', 2]]), strong([['Mango', 5]])], attributes, COLOR_STOPS).aromas,
  [{ name: 'Mango', count: 2, intensity: 6.5 }, { name: 'Rose', count: 1, intensity: 2 }]);
assert.strictEqual(t.aromaText([{ name: 'Rose', intensity: 2 }, { name: 'Mango', intensity: 8 }, { name: 'Old' }]), 'Mango 8, Rose 2, Old');
// an aroma needs an intensity before the rating is ready
assert.ok(t.ratingMissing('description', strong([['Mango', 8], ['Rose', null]])).endsWith(': Rose'));
assert.strictEqual(t.ratingMissing('description', strong([['Mango', 8]])), '');
// every kind of test has an explanation
assert.deepStrictEqual(t.TASTING_TYPE_INFO.map((x) => x.code), Object.keys(t.TASTING_TYPES));

assert.ok(/exposed schemas/.test(t.tastingErrorText({ code: 'PGRST106' })));
console.log('tasting: ok');
