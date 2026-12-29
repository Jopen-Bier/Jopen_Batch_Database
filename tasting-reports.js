// Sensory reports: calculations for tasting-reports.html and the search in
// tests (tasting-admin.html). Input: rows of the view sensory.sample_results.
// Test: tests/tasting-reports.test.js

const plainText = (text) => String(text || '').normalize('NFD').replace(/\p{M}/gu, '').toLowerCase();
/** Every word of the search is somewhere in the texts ("mooie 26394"). */
function matchesSearch(query, texts) {
  const hay = plainText(texts.filter(Boolean).join(' '));
  return plainText(query).split(/\s+/).filter(Boolean).every((word) => hay.includes(word));
}

/**
 * Recipes for a search in brewery and beer: every word occurs in one of the
 * two. A beer that starts with the search comes first, then by brewery and beer.
 * list: [{ brewery, beer, … }]
 */
function findRecipes(list, query) {
  const q = plainText(query).trim();
  const rank = (r) => (!q ? 0 : plainText(r.beer) === q ? 0 : plainText(r.beer).startsWith(q) ? 1 : 2);
  return list.filter((r) => matchesSearch(query, [r.brewery, r.beer]))
    .sort((a, b) => rank(a) - rank(b) || a.brewery.localeCompare(b.brewery) || a.beer.localeCompare(b.beer));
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
 * no batch and go together per beer, just like beers we did not brew.
 * [{ key, batch_number, beer_name, brewery, image_path, last, hbts, results: [{ test_type, tasters, aspects }], rows }]
 */
function reportByBatch(rows) {
  const groups = new Map();
  rows.forEach((row) => {
    const key = row.batch_number ? `batch-${row.batch_number}` : `trial-${row.recipe_group_id || row.beer_name}`;
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(row);
  });
  return [...groups].map(([key, list]) => {
    const sorted = [...list].sort((a, b) => b.opens_on.localeCompare(a.opens_on) || String(a.tank_code || a.sample_code || '').localeCompare(String(b.tank_code || b.sample_code || ''), 'en', { numeric: true }) || a.id - b.id);
    const { batch_number, beer_name, brewery, image_path, is_guest } = sorted[0];
    return {
      key, batch_number, beer_name, brewery, image_path, is_guest: !!is_guest, last: sorted[0].opens_on, rows: sorted,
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

/**
 * Description tests together, for the spider diagram.
 * aromas: [{ name, named, tasters, share (0-10: named by all = 10), intensity }], most named first.
 *   intensity = average of all tasters, 1-10; who does not name an aroma counts as 0.
 *   null when none of the samples has scores (tasted before the slider existed).
 * attributes: [{ code, name, category, levels, count, value }], value 0 (lowest level) to 1 (highest), in the given order.
 */
function tasteProfile(rows, attributes) {
  const valid = rows.filter((r) => r.profile && r.tasters);
  const tasters = valid.reduce((n, r) => n + r.tasters, 0);
  const isScored = (r) => r.profile.aromas.some((a) => a.scored);
  const scoredTasters = valid.filter(isScored).reduce((n, r) => n + r.tasters, 0);
  const aromas = new Map();
  const totals = {};
  valid.forEach((r) => {
    r.profile.aromas.forEach((a) => {
      const key = a.name.trim().toLowerCase();
      const x = aromas.get(key) || { name: a.name, named: 0, sum: 0 };
      x.named += a.named; x.sum += a.sum;
      aromas.set(key, x);
    });
    Object.entries(r.profile.attributes).forEach(([code, a]) => { const t = totals[code] = totals[code] || { count: 0, sum: 0 }; t.count += a.count; t.sum += a.sum; });
  });
  return {
    tasters, scoredTasters, samples: valid.length, scoredSamples: valid.filter(isScored).length,
    aromas: [...aromas.values()].map((a) => ({ name: a.name, named: a.named, tasters, share: (a.named / tasters) * 10, intensity: scoredTasters ? a.sum / scoredTasters : null }))
      .sort((a, b) => b.named - a.named || a.name.localeCompare(b.name)),
    attributes: attributes.filter((a) => totals[a.code] && a.levels)
      .map((a) => ({ code: a.code, name: a.name, category: a.category, levels: a.levels, is_extra: a.is_extra, count: totals[a.code].count, value: (totals[a.code].sum / totals[a.code].count - 1) / (a.levels.length - 1) })),
  };
}

/** Description samples per batch (a trial sample on its own), last tasted first: [{ key, label, rows }] */
function profileGroups(rows) {
  const groups = new Map();
  [...rows].sort((a, b) => b.opens_on.localeCompare(a.opens_on) || b.id - a.id).forEach((r) => {
    const key = r.batch_number ? `batch-${r.batch_number}` : `sample-${r.id}`;
    if (!groups.has(key)) groups.set(key, { key, label: r.batch_number ? `Batch ${r.batch_number}` : `${r.sample_code ? `Sample ${r.sample_code}, ` : ''}${r.test_name}`, rows: [] });
    groups.get(key).rows.push(r);
  });
  return [...groups.values()];
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { matchesSearch, findRecipes, beersPerBrewery, combineAspects, reportByBatch, scorePoints, scoresPerBeer, tasteProfile, profileGroups };
}
