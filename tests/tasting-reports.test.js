// node tests/tasting-reports.test.js
const assert = require('assert');
const t = require('../tasting-reports.js');

assert.ok(t.matchesSearch('manana 26394', ['GDV // Mango Mañana', '26394/16']));
assert.ok(t.matchesSearch('  ', ['x']));
assert.ok(!t.matchesSearch('mango 26395', ['GDV // Mango Mañana', '26394/16']));

assert.deepStrictEqual(t.beersPerBrewery([{ beer_name: 'Jopen // Mooie Nel Guava' }, { beer_name: 'Jopen // Mooie Nel' }, { beer_name: 'Jopen // Mooie Nel' }, { beer_name: 'Krab', brewery: 'Schelde' }, { beer_name: 'Loose' }]), [
  { brewery: 'Jopen', beers: [{ beer_name: 'Jopen // Mooie Nel', label: 'Mooie Nel' }, { beer_name: 'Jopen // Mooie Nel Guava', label: 'Mooie Nel Guava' }] },
  { brewery: 'Other', beers: [{ beer_name: 'Loose', label: 'Loose' }] },
  { brewery: 'Schelde', beers: [{ beer_name: 'Krab', label: 'Krab' }] }]);

const aspect = (yes, answered, scores) => ({ yes, answered, score_sum: scores.reduce((s, x) => s + x, 0), score_count: scores.length });
const row = (id, over) => ({ id, test_id: 1, test_name: 'Week 1', opens_on: '2026-12-01', test_type: 'true_to_brand', recipe_group_id: 'a', beer_name: 'Jopen // Adriaan',
  brewery: 'Jopen', image_path: null, batch_number: '26001', tank_code: 'HBT15', sample_code: null, tasters: 2, aspects: { overall: aspect(2, 2, [8, 6]) }, ...over });
const rows = [
  row(1),
  row(2, { tank_code: 'HBT9', tasters: 1, aspects: { overall: aspect(0, 1, [1]) } }),
  row(3, { test_id: 2, test_name: 'Warm room', opens_on: '2026-12-20', test_type: 'hedonic', aspects: { overall: aspect(0, 0, [5, 6]) } }),
  row(4, { test_id: 3, opens_on: '2026-12-10', batch_number: null, tank_code: null, sample_code: '5', test_type: 'hedonic', recipe_group_id: 'b', beer_name: 'Trial', tasters: 0, aspects: {} }),
  row(5, { test_id: 2, opens_on: '2026-12-20', test_type: 'description', tasters: 3, aspects: {} }),
];

const [first, second] = t.reportByBatch(rows);
assert.deepStrictEqual([first.batch_number, first.last, first.hbts, first.rows.map((r) => r.id)], ['26001', '2026-12-20', 2, [3, 5, 2, 1]]);
// combined: every rating counts once, so (8 + 6 + 1) / 3, not the mean of the two HBTs
assert.deepStrictEqual(first.results[0], { test_type: 'true_to_brand', tasters: 3, aspects: { overall: { yes: 2, answered: 3, score: 5 } } });
assert.deepStrictEqual(first.results.map((r) => r.test_type), ['true_to_brand', 'hedonic', 'description']);
assert.deepStrictEqual([second.batch_number, second.beer_name, second.results], [null, 'Trial', []]);

const points = t.scorePoints(rows);
assert.deepStrictEqual(points.map((p) => [p.date, p.test_type, p.score, p.tasters]), [['2026-12-01', 'true_to_brand', 5, 3], ['2026-12-20', 'hedonic', 5.5, 2]]);
assert.deepStrictEqual(t.scoresPerBeer(points), [{ beer_name: 'Jopen // Adriaan', last: '2026-12-20', true_to_brand: 5, hedonic: 5.5 }]);
assert.deepStrictEqual(t.scorePoints([row(9, { aspects: { overall: aspect(2, 2, []) } })]), []);   // yes/no without a score
console.log('tasting-reports: ok');
