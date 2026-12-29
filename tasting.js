// Tastings: scales, texts, aroma tree and result calculations, shared by
// tasting.html (tasters), tasting-admin.html (test managers) and the recipe
// editor (aroma tree). Tables: schema `sensory`. Test: tests/tasting.test.js

const TASTING_TYPES = { true_to_brand: 'True to Brand', hedonic: 'Hedonic', description: 'Description' };
// The tests to choose from, with an explanation (Manage tests, tab Tests).
// A new kind of test: add it here and in TASTING_TYPES.
const TASTING_TYPE_INFO = [
  { code: 'true_to_brand', question: 'Does the beer taste the way it should?',
    use: 'To check every filling of a beer we make more often.',
    tasters: 'Compare the beer with its taste profile: yes or no for visual, aroma, taste, mouthfeel and overall. A score from 1 to 9 and a comment are possible for each part.',
    result: 'How many tasters said yes for each part, and the average score. Reports: Batches and Score tracker.',
    note: 'The beer needs a taste profile. This test cannot be blind.' },
  { code: 'hedonic', question: 'How much do we like the beer?',
    use: 'For new recipes, trial samples and beer that was kept warm.',
    tasters: 'Give one score from 1 (Dislike Extremely) to 9 (Like Extremely). A comment is possible.',
    result: 'The average score and how the scores are spread. Reports: Batches and Score tracker.',
    note: 'Can be blind: tasters then see a sample number, not the beer.' },
  { code: 'description', question: 'What does the beer look, smell and taste like?',
    use: 'For a new beer without a taste profile, or to compare batches in detail.',
    tasters: 'Set sliders for visual, taste and mouthfeel. Choose aromas from the list and score how strong each one is, from 1 to 10.',
    result: 'The middle value of each slider and the aromas with their intensity. You can use it to fill in the taste profile. Reports: Spider diagram.',
    note: 'Can be blind: tasters then see a sample number, not the beer.' },
];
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
/** One filled sample: batch + HBT + package + week. Filled before and after a weekend = two samples. */
const filledSampleKey = (row) => [row.batch_id, row.tank_id || '', row.package_format, row.week_start || ''].join('|');
/** Is this filled sample already in the session? A sample without a filling day stands for every week. */
const isInSession = (row, samples) => samples.some((s) => s.batch_number === row.batch_number && (s.tank_code || '') === (row.tank_code || '')
  && s.package_format === row.package_format && (!s.filled_on || tastingWeekStart(s.filled_on) === row.week_start));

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
  if (sample.is_guest) return `Not brewed by us${sample.sample_code ? ` · sample ${sample.sample_code}` : ''}`;
  if (!sample.batch_number) return `Trial sample ${sample.sample_code}`;
  return [`Batch ${tastingBatchCode(sample)}`, TASTING_PACKAGES[sample.package_format] || sample.package_format,
    sample.filled_on ? `filled ${tastingDay(sample.filled_on)}` : '', sample.sample_code].filter(Boolean).join(' · ');
}

/** Short, for a list: '26394/16', 'Sample 2' or 'Not brewed by us'. */
const sampleShort = (sample) => tastingBatchCode(sample) || (sample.sample_code ? `Sample ${sample.sample_code}` : 'Not brewed by us');

/** "Brewery // Beer" in two parts; a name without brewery gets the brewery of the recipe. */
function splitBeerName(row) {
  const [first, ...rest] = String(row.beer_name || '').split(' // ');
  return rest.length ? { brewery: first, beer: rest.join(' // ') } : { brewery: row.brewery || '', beer: first };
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
  const noIntensity = rating.aromas.filter((x) => !x.intensity).map((x) => x.name);
  if (noIntensity.length) return `Score how strong this aroma is: ${noIntensity.join(', ')}`;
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

/** 'Mango 7, Citrus 4': the strongest first. */
const aromaText = (aromas) => [...aromas].sort((a, b) => (b.intensity || 0) - (a.intensity || 0)).map((a) => a.name + (a.intensity ? ` ${a.intensity}` : '')).join(', ');

/** Median per attribute, aromas by how often they were named and how strong, and the texts for the taste profile. */
function descriptionSummary(ratings, attributes, colorStops) {
  const valid = ratings.filter((r) => !r.is_excluded);
  const values = attributes.map((a) => {
    const level = tastingMedian(valid.map((r) => r.attributes[a.code]));
    return { ...a, level, label: attributeLabel(a, level, colorStops), n: valid.filter((r) => r.attributes[a.code] !== undefined).length };
  }).filter((a) => a.level !== null);
  const found = new Map();
  valid.forEach((r) => new Map(r.aromas.map((x) => [x.name, x.intensity])).forEach((intensity, name) => found.set(name, [...(found.get(name) || []), intensity])));
  const aromas = [...found].map(([name, list]) => ({ name, count: list.length, intensity: tastingMean(list) }))
    .sort((a, b) => b.count - a.count || (b.intensity || 0) - (a.intensity || 0) || a.name.localeCompare(b.name));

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
  module.exports = { TASTING_TYPES, TASTING_TYPE_INFO, aromaText, HEDONIC_LABELS, TASTING_ASPECTS, tastingAddDays, tastingWeekStart, tastingToday, tastingTestState, tastingTestName,
    filledSampleKey, isInSession, tastingBatchCode, sampleTitle, sampleLine, sampleShort, splitBeerName, beerInitials, proposedSampleKeys, emptyRating, ratingMissing,
    buildAromaTree, recipeFlavorTree, compoundAromas, searchAromas, tastingMean, tastingMedian, trueToBrandSummary, hedonicSummary,
    descriptionSummary, tastingErrorText };
}
