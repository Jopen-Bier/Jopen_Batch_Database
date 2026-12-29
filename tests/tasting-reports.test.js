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
// Recipe search: in brewery and beer, the beer itself first
const recipes = [['Jopen', 'Mooie Nel Guava'], ['Bird', 'Kerstmus'], ['Jopen', 'Mooie Nel'], ['Anders', 'Oude Mooie Nel']].map(([brewery, beer]) => ({ brewery, beer }));
assert.deepStrictEqual(t.findRecipes(recipes, 'mooie nel').map((r) => r.beer), ['Mooie Nel', 'Mooie Nel Guava', 'Oude Mooie Nel']);
assert.deepStrictEqual(t.findRecipes(recipes, 'jopen guava').map((r) => r.beer), ['Mooie Nel Guava']);
assert.deepStrictEqual(t.findRecipes(recipes, '').map((r) => r.brewery), ['Anders', 'Bird', 'Jopen', 'Jopen']);
// Two beers we did not brew do not go together
assert.strictEqual(t.reportByBatch(['A // One', 'B // Two'].map((beer_name, id) => ({ id, beer_name, is_guest: true, recipe_group_id: null, test_type: 'hedonic', tasters: 1, opens_on: '2026-01-01', aspects: {} }))).length, 2);

// Spider diagram: who does not name an aroma counts as 0; samples without scores do not count for the intensity
const attrs = [{ code: 'color', name: 'Color', category: 'visual', levels: null }, { code: 'sweet', name: 'Sweet', category: 'taste', levels: ['None', 'Low', 'Medium', 'High'] }, { code: 'body', name: 'Body', category: 'mouthfeel', levels: ['Thin', 'Medium', 'Thick'] }];
const desc = (id, batch, tasters, aromas, attributes, date = '2026-05-01') => ({ id, batch_number: batch, sample_code: 'A', test_name: 'T', opens_on: date, tasters, profile: { aromas: aromas.map(([name, named, scored, sum]) => ({ name, named, scored, sum })), attributes } });
const spiderRows = [desc(1, '1', 4, [['Mango', 2, 2, 14], ['Rose', 1, 1, 2]], { sweet: { count: 4, sum: 10 }, color: { count: 1, sum: 9 } }), desc(2, '1', 2, [['mango', 2, 0, 0]], { body: { count: 2, sum: 6 } }, '2026-06-01'), desc(3, null, 0, [], {})];
const spider = t.tasteProfile(spiderRows, attrs);
assert.deepStrictEqual([spider.tasters, spider.scoredTasters, spider.samples, spider.scoredSamples], [6, 4, 2, 1]);
assert.deepStrictEqual(spider.aromas.map((a) => [a.name, a.named, a.intensity]), [['Mango', 4, 3.5], ['Rose', 1, 0.5]]);
assert.deepStrictEqual(spider.attributes.map((a) => [a.code, a.value]), [['sweet', 0.5], ['body', 1]]);
assert.strictEqual(t.tasteProfile([spiderRows[1]], attrs).aromas[0].intensity, null);
assert.deepStrictEqual(t.profileGroups(spiderRows).map((g) => [g.label, g.rows.length]), [['Batch 1', 2], ['Sample A, T', 1]]);

console.log('tasting-reports: ok');
