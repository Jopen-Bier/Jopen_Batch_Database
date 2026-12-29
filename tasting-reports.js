// Sensory reports: calculations for tasting-reports.html and the search in
// tests (tasting-admin.html). Input: rows of the view sensory.sample_results.
// Test: tests/tasting-reports.test.js

const plainText = (text) => String(text || '').normalize('NFD').replace(/\p{M}/gu, '').toLowerCase();
/** Every word of the search is somewhere in the texts ("mooie 26394"). */
function matchesSearch(query, texts) {
  const hay = plainText(texts.filter(Boolean).join(' '));
  return plainText(query).split(/\s+/).filter(Boolean).every((word) => hay.includes(word));
}

/** The different beers for a choice list: [{ brewery, beers: [{ beer_name, label }] }], label without the brewery. */
function beersPerBrewery(rows) {
  const groups = new Map();
  rows.forEach((row) => {
    const [first, ...rest] = row.beer_name.split(' // ');
    const brewery = rest.length ? first : row.brewery || 'Other';
    if (!groups.has(brewery)) groups.set(brewery, new Map());
    groups.get(brewery).set(row.beer_name, rest.join(' // ') || first);
  });
  return [...groups].sort((a, b) => a[0].localeCompare(b[0]))
    .map(([brewery, beers]) => ({ brewery, beers: [...beers].map(([beer_name, label]) => ({ beer_name, label })).sort((a, b) => a.label.localeCompare(b.label)) }));
}

/** Result of several samples together: every rating counts once. { code: { yes, answered, score } } */
function combineAspects(rows) {
  const total = {};
  rows.forEach((row) => Object.entries(row.aspects || {}).forEach(([code, a]) => {
    const t = total[code] = total[code] || { yes: 0, answered: 0, sum: 0, count: 0 };
    t.yes += a.yes; t.answered += a.answered; t.sum += a.score_sum; t.count += a.score_count;
  }));
  return Object.fromEntries(Object.entries(total).map(([code, t]) => [code, { yes: t.yes, answered: t.answered, score: t.count ? t.sum / t.count : null }]));
}

/**
 * Samples per batch, all HBTs together, last tasted first. Trial samples have
 * no batch and go together per beer.
 * [{ key, batch_number, beer_name, brewery, image_path, last, hbts, results: [{ test_type, tasters, aspects }], rows }]
 */
function reportByBatch(rows) {
  const groups = new Map();
  rows.forEach((row) => {
    const key = row.batch_number ? `batch-${row.batch_number}` : `trial-${row.recipe_group_id}`;
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(row);
  });
  return [...groups].map(([key, list]) => {
    const sorted = [...list].sort((a, b) => b.opens_on.localeCompare(a.opens_on) || String(a.tank_code || a.sample_code || '').localeCompare(String(b.tank_code || b.sample_code || ''), 'en', { numeric: true }) || a.id - b.id);
    const { batch_number, beer_name, brewery, image_path } = sorted[0];
    return {
      key, batch_number, beer_name, brewery, image_path, last: sorted[0].opens_on, rows: sorted,
      hbts: new Set(sorted.map((r) => r.tank_code).filter(Boolean)).size,
      results: ['true_to_brand', 'hedonic', 'description'].map((type) => {
        const ofType = sorted.filter((r) => r.test_type === type && r.tasters);
        return { test_type: type, tasters: ofType.reduce((s, r) => s + r.tasters, 0), aspects: combineAspects(ofType) };
      }).filter((r) => r.tasters),
    };
  }).sort((a, b) => b.last.localeCompare(a.last) || String(b.batch_number || '').localeCompare(String(a.batch_number || '')));
}

/** Points of the score tracker: one per beer, test and type; the HBTs in that test together. Oldest first. */
function scorePoints(rows) {
  const points = new Map();
  rows.filter((r) => r.test_type !== 'description' && r.tasters).forEach((row) => {
    const key = [row.test_id, row.test_type, row.beer_name].join('|');
    if (!points.has(key)) points.set(key, []);
    points.get(key).push(row);
  });
  return [...points.values()].map((list) => {
    const overall = combineAspects(list).overall || { score: null };
    return { test_id: list[0].test_id, test_name: list[0].test_name, test_type: list[0].test_type, date: list[0].opens_on, beer_name: list[0].beer_name,
      score: overall.score, tasters: list.reduce((s, r) => s + r.tasters, 0), rows: list };
  }).filter((p) => p.score !== null).sort((a, b) => a.date.localeCompare(b.date) || a.test_id - b.test_id);
}

/** Average per beer and type over the points (every taster counts once). */
function scoresPerBeer(points) {
  const beers = new Map();
  points.forEach((p) => {
    if (!beers.has(p.beer_name)) beers.set(p.beer_name, { beer_name: p.beer_name, last: p.date, true_to_brand: { sum: 0, n: 0 }, hedonic: { sum: 0, n: 0 } });
    const beer = beers.get(p.beer_name);
    if (p.date > beer.last) beer.last = p.date;
    p.rows.forEach((r) => { const o = (r.aspects || {}).overall; if (o) { beer[p.test_type].sum += o.score_sum; beer[p.test_type].n += o.score_count; } });
  });
  const mean = (x) => (x.n ? x.sum / x.n : null);
  return [...beers.values()].map((b) => ({ beer_name: b.beer_name, last: b.last, true_to_brand: mean(b.true_to_brand), hedonic: mean(b.hedonic) }))
    .sort((a, b) => a.beer_name.localeCompare(b.beer_name));
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { matchesSearch, beersPerBrewery, combineAspects, reportByBatch, scorePoints, scoresPerBeer };
}
