// node tests/filling-overview.test.js
const assert = require('assert');
const f = require('../filling-overview.js');

// ISO weeks
assert.deepStrictEqual(f.isoWeek('2026-01-05'), { year: 2026, week: 2, key: '2026-W02' });
assert.deepStrictEqual(f.isoWeek('2026-01-01'), { year: 2026, week: 1, key: '2026-W01' });
assert.strictEqual(f.isoWeek('2027-01-01').key, '2026-W53');
assert.strictEqual(f.isoWeek('2026-11-30').week, 49);

// Columns: variants of a size share one column
const art = (id, code, format, l) => ({ id, code, package_format: format, liters_per_unit: l });
const articles = new Map([
  [1, art(1, 'box_12x33_can', 'can', 3.96)],
  [2, art(2, 'box_can_printed_12x33cl', 'can', '3.96')],
  [3, art(3, 'jopen_keg_20', 'keg', 20)],
  [4, art(4, 'keykeg_20', 'keg', 20)],
  [5, art(5, 'box_12x33_blank', 'bottle', 3.96)],
  [6, art(6, 'tank_jopenkerk', 'tank', 100)],
  [7, art(7, 'odd_size', 'keg', 15)],
]);
assert.strictEqual(f.columnFor(articles.get(1)).key, 'can_3.96');
assert.strictEqual(f.columnFor(articles.get(2)).key, 'can_3.96');
assert.strictEqual(f.columnFor(articles.get(4)).label, '20L');
assert.strictEqual(f.columnFor(articles.get(5)).format, 'bottle');
assert.deepStrictEqual(f.columnFor(articles.get(7)), { key: 'keg_15', format: 'keg', label: '15 L', extra: true });
assert.strictEqual(f.articleVariant(articles.get(1)), null);
assert.strictEqual(f.articleVariant(articles.get(2)), 'printed can');
assert.strictEqual(f.articleVariant(articles.get(4)), 'KeyKeg');
assert.strictEqual(f.articleVariant(articles.get(5)), 'blanco');

// Checks: burst bottles only for bottles
const allOk = { is_first_package_checked: true, is_fill_tube_checked_first: true, is_fill_tube_checked_end: true, are_burst_bottles_controlled: null };
assert.deepStrictEqual(f.missingChecks(allOk, 'can'), []);
assert.deepStrictEqual(f.missingChecks(allOk, 'bottle'), ['Burst bottles under control']);
assert.strictEqual(f.missingChecks({}, 'keg').length, 3);

// Rows
const ctx = {
  articles,
  batches: new Map([[10, { id: 10, batch_number: '26329', name: 'Aperolling', recipe_id: 100, mdrank_processed_at: null }],
                    [11, { id: 11, batch_number: '26330', name: 'Batch name only', recipe_id: 999, mdrank_processed_at: '2026-12-01T10:00:00Z' }]]),
  recipes: new Map([[100, { id: 100, name: 'Aperolling in the DIPA', brewery_id: 1, recipe_group_id: 'g1' }]]),
  breweries: new Map([[1, { id: 1, name: 'Jopen' }], [2, { id: 2, name: 'Collab Co' }]]),
  products: new Map([[7, { id: 7, name: 'Aperolling', brewery_id: 1 }], [8, { id: 8, name: 'Aperolling Collab', brewery_id: 2 }]]),
  productDefaults: new Map([['g1', 7]]),
  users: new Map([['u1', { id: 'u1', name: 'Tess W', initials: 'TW' }], ['u2', { id: 'u2', name: 'Other', initials: 'OT' }]]),
  hbts: new Map([[50, { id: 50, tank_id: 500 }]]),
  tanks: new Map([[500, { id: 500, number: 16, code: 'HBT16' }]]),
};
const sessions = [
  { id: 1, batch_id: 10, filling_date: '2026-11-30', batch_hbt_id: 50, package_format: 'can', ...allOk },
  { id: 2, batch_id: 10, filling_date: '2026-11-30', batch_hbt_id: 50, package_format: null, is_first_package_checked: true,
    product_id: 8, brewery_id: 2, reported_by: 'u2', comment: ' blanco labels ', best_before_date: '2028-05-30' },
  { id: 3, batch_id: 11, filling_date: '2026-12-01', batch_hbt_id: null, package_format: 'tank' },
];
const lines = [
  { id: 2, filling_session_id: 1, article_id: 1, quantity: 300, created_by: 'u2', comment: null },
  { id: 1, filling_session_id: 1, article_id: 2, quantity: '126', created_by: 'u1', comment: 'export pallets ' },
  { id: 3, filling_session_id: 2, article_id: 3, quantity: 200, created_by: 'u1', comment: null },
  { id: 4, filling_session_id: 2, article_id: 4, quantity: 66, created_by: 'u1', comment: null },
  { id: 5, filling_session_id: 2, article_id: 1, quantity: null, created_by: 'u1', comment: null },
];
const rows = f.buildSessionRows(sessions, lines, ctx);
const [r1, r2, r3] = rows;
assert.strictEqual(r1.units['can_3.96'], 426);
assert.strictEqual(Math.round(r1.hl * 1000), 16870);              // 426 × 3.96 L
assert.strictEqual(r1.note, '126x printed can 12x33; export pallets');
assert.strictEqual(r1.reportedBy, 'TW');                         // first booked line (lowest id)
assert.strictEqual(r1.tank, 16);
assert.strictEqual(r1.client, 'Jopen');
assert.strictEqual(r1.beer, 'Aperolling');                       // recipe's default product
assert.strictEqual(r1.productFrom, 'default');
assert.strictEqual(r1.bestBefore, null);
assert.strictEqual(r1.checksDone, true);
assert.strictEqual(r1.weekKey, '2026-W49');
assert.strictEqual(r2.units['keg_20'], 266);
assert.strictEqual(r2.hl, 53.2);
assert.strictEqual(r2.format, 'keg');                            // from articles when the session has none
assert.strictEqual(r2.note, 'blanco labels; 66x KeyKeg 20L');     // session comment first
assert.strictEqual(r2.beer, 'Aperolling Collab');                 // product chosen on the session
assert.strictEqual(r2.productFrom, 'session');
assert.strictEqual(r2.client, 'Collab Co');
assert.strictEqual(r2.reportedBy, 'OT');                          // reported_by beats the first booked line
assert.strictEqual(r2.bestBefore, '2028-05-30');
assert.deepStrictEqual(r2.warnings, []);
assert.strictEqual(r2.missingChecks.length, 2);
assert.strictEqual(r3.hl, 0);
assert.strictEqual(r3.beer, 'Batch name only');                  // recipe not visible → batch name
assert.deepStrictEqual(r3.warnings, ['No articles booked in the filling report', 'No recipe linked']);
assert.strictEqual(r3.mdrankDone, true);
assert.strictEqual(r3.reportedBy, null);

// No product at all: recipe name, flagged; client from the recipe
const [r4] = f.buildSessionRows([sessions[0]], lines, { ...ctx, productDefaults: new Map() });
assert.strictEqual(r4.beer, 'Aperolling in the DIPA');
assert.strictEqual(r4.productId, null);
assert.strictEqual(r4.client, 'Jopen');
assert.strictEqual(r4.warnings.length, 1);
assert.ok(r4.warnings[0].startsWith('No product'));

// Summary
const s = f.summarise(rows);
assert.strictEqual(Math.round(s.hl * 1000), 70070);
assert.deepStrictEqual([s.sessions, s.batches, s.days, s.withWarnings, s.checksOpen], [3, 2, 2, 1, 2]);
assert.strictEqual(Math.round(s.byFormat.keg * 10), 532);
assert.strictEqual(s.unitsByColumn['keg_20'], 266);
assert.deepStrictEqual(s.weeks.map((w) => w.key), ['2026-W49']);
assert.deepStrictEqual(f.usedColumns(rows).map((c) => c.key), ['can_3.96', 'keg_20']);

console.log('filling-overview tests passed');
