// Tastings: scales, texts, aroma tree and result calculations, shared by
// tasting.html (tasters), tasting-admin.html (test managers) and the recipe
// editor (aroma tree). Tables: schema `sensory`. Test: tests/tasting.test.js

const TASTING_TYPES = { true_to_brand: 'True to Brand', hedonic: 'Hedonic', description: 'Description' };
const HEDONIC_LABELS = ['Dislike Extremely', 'Dislike Very Much', 'Dislike Moderately', 'Dislike Slightly', 'Neither Like Nor Dislike',
  'Like Slightly', 'Like Moderately', 'Like Very Much', 'Like Extremely'];
const TASTING_ASPECTS = [
  { code: 'visual', name: 'Visual' }, { code: 'aroma', name: 'Aroma' }, { code: 'taste', name: 'Taste' },
  { code: 'mouthfeel', name: 'Mouthfeel' }, { code: 'overall', name: 'Overall' },
];
const TASTING_PACKAGES = { bottle: 'Bottle', can: 'Can', keg: 'Keg' };
const TASTING_FOAM_HEX = ['#fbf8ef', '#d9b98a', '#a87443', '#5d3a1e', '#1d1511'];
const TASTING_IMAGE_BUCKET = 'tasting-images';

// ------------------------------------------------------------------- dates
const tastingAddDays = (iso, days) => new Date(Date.parse(iso + 'T00:00:00Z') + days * 864e5).toISOString().slice(0, 10);
/** Monday of the week of a yyyy-mm-dd date. */
const tastingWeekStart = (iso) => tastingAddDays(iso, -((new Date(iso + 'T00:00:00Z').getUTCDay() + 6) % 7));
/** Today in Amsterdam, yyyy-mm-dd (as the database decides whether a test is open). */
const tastingToday = (now = new Date()) => new Intl.DateTimeFormat('en-CA', { timeZone: 'Europe/Amsterdam', year: 'numeric', month: '2-digit', day: '2-digit' }).format(now);
const tastingDay = (iso) => (iso ? new Date(iso + 'T00:00:00Z').toLocaleDateString('en-GB', { day: 'numeric', month: 'short', timeZone: 'UTC' }) : '');

/** open | planned | closed */
function tastingTestState(test, today) {
  if (test.closed_at || test.closes_on < today) return 'closed';
  return test.opens_on > today ? 'planned' : 'open';
}

/** 'Core beer week 52 2026' for a program and a filling week. */
function tastingTestName(program, week) {
  const base = program.name.replace(/^weekly\s+/i, '');
  return `${base.charAt(0).toUpperCase()}${base.slice(1)}${week ? ` week ${week.week} ${week.year}` : ''}`;
}

// ----------------------------------------------------------------- samples
/** One filled sample: batch + HBT + package. */
const filledSampleKey = (row) => [row.batch_id, row.tank_id || '', row.package_format].join('|');

/** '26394/16', as written on the sample. */
function tastingBatchCode(sample) {
  if (!sample.batch_number) return '';
  const tank = String(sample.tank_code || '').replace(/^HBT/i, '');
  return sample.batch_number + (tank ? '/' + tank : '');
}

function sampleTitle(sample) {
  return sample.beer_name || `Sample ${sample.sample_code || sample.number}`;
}

function sampleLine(sample) {
  if (!sample.beer_name) return 'Blind sample';
  if (!sample.batch_number) return `Trial sample ${sample.sample_code}`;
  return [`Batch ${tastingBatchCode(sample)}`, TASTING_PACKAGES[sample.package_format] || sample.package_format,
    sample.filled_on ? `filled ${tastingDay(sample.filled_on)}` : ''].filter(Boolean).join(' · ');
}

/** Two letters for a beer without a picture. */
function beerInitials(name) {
  // "Brewery // Beer": the beer decides, not the brewery
  const words = String(name || '').split('//').pop().split(/[^\p{L}\p{N}]+/u).filter(Boolean);
  return (words.length > 1 ? words[0][0] + words[1][0] : (words[0] || '?').slice(0, 2)).toUpperCase();
}

/**
 * Samples ticked for a new test: for True to Brand the beers with a complete
 * taste description, one HBT per batch and package (the rest is optional); else none.
 */
function proposedSampleKeys(rows, testType) {
  if (testType !== 'true_to_brand') return [];
  const seen = new Set();
  return rows.filter((r) => {
    const beer = r.batch_id + '|' + r.package_format;
    if (!r.has_target || seen.has(beer)) return false;
    seen.add(beer);
    return true;
  }).map(filledSampleKey);
}

// ----------------------------------------------------------------- ratings
const emptyRating = () => ({ submitted_at: null, aspects: {}, attributes: {}, aromas: [] });

/** What is still missing before a rating can be submitted, or ''. */
function ratingMissing(testType, rating) {
  const a = rating.aspects;
  if (testType === 'true_to_brand') {
    const open = TASTING_ASPECTS.filter((x) => typeof (a[x.code] || {}).is_true_to_brand !== 'boolean').map((x) => x.name.toLowerCase());
    return open.length ? `Answer yes or no for: ${open.join(', ')}` : '';
  }
  if (testType === 'hedonic') return (a.overall || {}).score ? '' : 'Choose a score';
  return Object.keys(rating.attributes).length || rating.aromas.length ? '' : 'Rate at least one attribute or add an aroma';
}

// ------------------------------------------------------------------ aromas
/** Rows -> tree of { id, name, is_compound, subs }, in list order; hidden ones left out unless asked. */
function buildAromaTree(rows, withHidden = false) {
  const children = new Map();
  rows.filter((r) => withHidden || r.is_active).forEach((r) => {
    const key = r.parent_id || 0;
    if (!children.has(key)) children.set(key, []);
    children.get(key).push(r);
  });
  const level = (parentId) => (children.get(parentId) || [])
    .sort((a, b) => a.sort_order - b.sort_order || a.name.localeCompare(b.name))
    .map((r) => ({ ...r, subs: level(r.id) }));
  return level(0);
}

/** Tree for the recipe flavor keywords: names only, without the chemicals. */
function recipeFlavorTree(rows) {
  const plain = (node) => (node.subs.length ? { name: node.name, subs: node.subs.map(plain) } : { name: node.name });
  return buildAromaTree(rows).filter((n) => !n.is_compound).map(plain);
}

/** compound id -> names of what it smells of. */
function compoundAromas(rows, links) {
  const name = new Map(rows.map((r) => [r.id, r.name]));
  const out = new Map();
  links.forEach((l) => {
    if (!name.has(l.aroma_id)) return;
    if (!out.has(l.compound_id)) out.set(l.compound_id, []);
    out.get(l.compound_id).push(name.get(l.aroma_id));
  });
  out.forEach((names) => names.sort((a, b) => a.localeCompare(b)));
  return out;
}

/** Flat search: names first, then chemicals that smell of the term. */
function searchAromas(tree, smells, term) {
  const q = term.trim().toLowerCase();
  if (!q) return [];
  const byName = [];
  const bySmell = [];
  const walk = (nodes, path) => nodes.forEach((n) => {
    if (n.name.toLowerCase().includes(q)) byName.push({ ...n, path });
    else if ((smells.get(n.id) || []).some((s) => s.toLowerCase().includes(q))) bySmell.push({ ...n, path });
    walk(n.subs, [...path, n.name]);
  });
  walk(tree, []);
  const rank = (n) => (n.name.toLowerCase().startsWith(q) ? 0 : 1);
  return [...byName.sort((a, b) => rank(a) - rank(b)), ...bySmell];
}

// ----------------------------------------------------------------- results
const tastingMean = (values) => {
  const v = values.filter((x) => typeof x === 'number');
  return v.length ? v.reduce((s, x) => s + x, 0) / v.length : null;
};
/** Lower median: always a level that exists on the scale. */
function tastingMedian(values) {
  const v = values.filter((x) => typeof x === 'number').sort((a, b) => a - b);
  return v.length ? v[Math.floor((v.length - 1) / 2)] : null;
}

/** Per aspect: { code, name, yes, answered, score } over the ratings that count. */
function trueToBrandSummary(ratings) {
  const valid = ratings.filter((r) => !r.is_excluded);
  return TASTING_ASPECTS.map((a) => {
    const rows = valid.map((r) => r.aspects[a.code]).filter(Boolean);
    const answers = rows.filter((x) => typeof x.is_true_to_brand === 'boolean');
    return { ...a, yes: answers.filter((x) => x.is_true_to_brand).length, answered: answers.length, score: tastingMean(rows.map((x) => x.score)) };
  });
}

/** { mean, n, counts } — counts[0] = Dislike Extremely … counts[8] = Like Extremely. */
function hedonicSummary(ratings) {
  const scores = ratings.filter((r) => !r.is_excluded).map((r) => (r.aspects.overall || {}).score).filter((s) => typeof s === 'number');
  const counts = Array(9).fill(0);
  scores.forEach((s) => { counts[s - 1] += 1; });
  return { mean: tastingMean(scores), n: scores.length, counts };
}

const attributeLabel = (attribute, level, colorStops) => {
  if (level === null || level === undefined) return '';
  if (attribute.levels) return attribute.levels[level - 1] || '';
  return ((colorStops || []).find((s) => s.srm === level) || {}).label || '';
};

/** Median per attribute, aromas by how often they were named, and the texts for the taste profile. */
function descriptionSummary(ratings, attributes, colorStops) {
  const valid = ratings.filter((r) => !r.is_excluded);
  const values = attributes.map((a) => {
    const level = tastingMedian(valid.map((r) => r.attributes[a.code]));
    return { ...a, level, label: attributeLabel(a, level, colorStops), n: valid.filter((r) => r.attributes[a.code] !== undefined).length };
  }).filter((a) => a.level !== null);
  const counts = new Map();
  valid.forEach((r) => new Set(r.aromas.map((x) => x.name)).forEach((name) => counts.set(name, (counts.get(name) || 0) + 1)));
  const aromas = [...counts].map(([name, count]) => ({ name, count })).sort((a, b) => b.count - a.count || a.name.localeCompare(b.name));

  const word = (code) => ((values.find((v) => v.code === code) || {}).label || '').toLowerCase();
  const sentence = (parts) => { const t = parts.filter(Boolean).join(', '); return t ? t[0].toUpperCase() + t.slice(1) + '.' : ''; };
  const list = (category) => sentence(values.filter((v) => v.category === category && v.label !== 'None').map((v) => `${v.label.toLowerCase()} ${v.name.toLowerCase()}`));
  const haze = word('haze');
  const foam = word('foam_quantity');
  // An aroma counts for the profile when at least a third (and two, if there are) of the tasters name it.
  const needed = Math.max(Math.min(2, valid.length), Math.ceil(valid.length / 3));
  return {
    n: valid.length, values, aromas,
    profile: {
      visual: sentence([word('color') && `${word('color')} color`, haze && (haze === 'clear' ? 'clear' : `${haze} haze`),
        foam === 'none' ? 'no foam' : (foam || word('foam_color')) && [foam, word('foam_color'), 'foam'].filter(Boolean).join(' '),
        word('lacing') && `${word('lacing') === 'none' ? 'no' : word('lacing')} lacing`]),
      aroma: sentence(aromas.filter((a) => a.count >= needed).map((a) => a.name.toLowerCase())),
      taste: list('taste'),
      mouthfeel: list('mouthfeel'),
    },
  };
}

// ---------------------------------------------------------------- pictures
const pictureKey = (text) => String(text || '').normalize('NFD').replace(/\p{M}/gu, '').toLowerCase().replace(/[^a-z0-9]/g, '');
/**
 * The beer a picture belongs to, by file name: { name, isExact } or null.
 * beerNames are names for tasters ("Brewery // Beer"). Exact = the file is
 * named after the beer. Otherwise one name may be the start of the other
 * ("Adriaan Wit" and Adriaan); the longest wins, a tie gives nothing.
 */
function matchPicture(fileName, beerNames) {
  const file = pictureKey(String(fileName || '').replace(/\.[a-z0-9]+$/i, ''));
  if (!file) return null;
  const beers = beerNames.map((name) => ({ name, full: pictureKey(name), beer: pictureKey(String(name).split('//').pop()) }));
  const only = (list) => (list.length === 1 ? list[0].name : null);
  const exact = only(beers.filter((b) => b.full === file)) || only(beers.filter((b) => b.beer === file));
  if (exact) return { name: exact, isExact: true };
  if (beers.some((b) => b.beer === file)) return null;   // same beer name at two breweries
  const near = beers.filter((b) => Math.min(b.beer.length, file.length) >= 5 && (b.beer.startsWith(file) || file.startsWith(b.beer)));
  const shared = (b) => Math.min(b.beer.length, file.length);
  const longest = Math.max(0, ...near.map(shared));
  const name = only(near.filter((b) => shared(b) === longest));
  return name ? { name, isExact: false } : null;
}

// ------------------------------------------------------------ page helpers
/** Signed links for the pictures: Map path -> url. A missing picture shows the initials. */
async function loadTastingImages(client, paths) {
  const unique = [...new Set(paths.filter(Boolean))];
  if (!unique.length) return new Map();
  const { data } = await client.storage.from(TASTING_IMAGE_BUCKET).createSignedUrls(unique, 6 * 3600);
  return new Map((data || []).filter((d) => d.signedUrl).map((d) => [d.path, d.signedUrl]));
}

/** Text for a failed request; names the one set-up step that is easily missed. */
function tastingErrorText(error) {
  if (error && error.code === 'PGRST106') return 'The tasting tables are not reachable yet: add "sensory" to the exposed schemas (Supabase > Project Settings > Data API).';
  if (error && /fetch|network/i.test(error.message || '')) return 'No connection. Check your internet and try again.';
  return (error && error.message) || 'Something went wrong. Try again.';
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { TASTING_TYPES, HEDONIC_LABELS, TASTING_ASPECTS, tastingAddDays, tastingWeekStart, tastingToday, tastingTestState, tastingTestName,
    filledSampleKey, tastingBatchCode, sampleTitle, sampleLine, beerInitials, matchPicture, proposedSampleKeys, emptyRating, ratingMissing,
    buildAromaTree, recipeFlavorTree, compoundAromas, searchAromas, tastingMean, tastingMedian, trueToBrandSummary, hedonicSummary,
    descriptionSummary, tastingErrorText };
}
