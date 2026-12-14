// ============================================================================
// filling-overview.js — Filling overview: one row per filling session, built
// from the filling reports (articles booked in), grouped per package size.
//
// Volume = the articles booked in (not the HBT volume). Article variants of
// the same size (KegsUnited / KeyKeg / GdV keg, labelled / printed can,
// blanco box) share one column; the variant goes into the row note.
// Browser + Node (tests/filling-overview.test.js).
// ============================================================================

// Columns of the overview, in order. An article lands in the column of its
// package format and litres per unit.
const OVERVIEW_COLUMNS = [
  { key: 'bottle_3.96', format: 'bottle', label: '12x33' },
  { key: 'bottle_7.92', format: 'bottle', label: '24x33' },
  { key: 'bottle_4.5', format: 'bottle', label: '6x75' },
  { key: 'bottle_9', format: 'bottle', label: '12x75' },
  { key: 'can_3.96', format: 'can', label: '12x33' },
  { key: 'can_7.92', format: 'can', label: '24x33' },
  { key: 'can_5.28', format: 'can', label: '12x44' },
  { key: 'can_10.56', format: 'can', label: '24x44' },
  { key: 'keg_20', format: 'keg', label: '20L' },
  { key: 'keg_30', format: 'keg', label: '30L' },
  { key: 'keg_50', format: 'keg', label: '50L' },
  { key: 'tank_100', format: 'tank', label: 'HL' },
];
const OVERVIEW_FORMATS = [
  { code: 'bottle', label: 'Bottle' },
  { code: 'can', label: 'Can' },
  { code: 'keg', label: 'Keg' },
  { code: 'tank', label: 'Tank' },
];

// Checks of the Filling tab; burst bottles only for bottle sessions.
const FILLING_CHECKS = [
  { field: 'is_first_package_checked', label: 'First package check' },
  { field: 'is_fill_tube_checked_first', label: 'Fill tube detection · first package' },
  { field: 'is_fill_tube_checked_end', label: 'Fill tube detection · end of batch' },
  { field: 'are_burst_bottles_controlled', label: 'Burst bottles under control', format: 'bottle' },
];

function columnKey(article) {
  return `${article.package_format}_${Number(article.liters_per_unit)}`;
}

// Column of an article; a size without a fixed column gets its own.
function columnFor(article) {
  const key = columnKey(article);
  return OVERVIEW_COLUMNS.find((c) => c.key === key)
    || { key, format: article.package_format, label: `${Number(article.liters_per_unit)} L`, extra: true };
}

// Variant name for the note: null for the standard article of a size.
function articleVariant(article) {
  const code = article.code || '';
  if (code.includes('blank')) return 'blanco';
  if (code.includes('printed')) return 'printed can';
  if (code.startsWith('keykeg')) return 'KeyKeg';
  if (code.startsWith('gbr_door_vrouwen')) return 'GdV keg';
  if (code.startsWith('other_keg')) return 'other keg';
  return null;
}

// isoWeek() comes from jopen-utils.js (also used by QA intake control); in
// Node it is loaded here.
if (typeof module !== 'undefined' && module.exports && typeof isoWeek === 'undefined') {
  var { isoWeek } = require('./jopen-utils.js');   // eslint-disable-line no-var
}

// Checks not done for a session (labels). Empty list = all done.
function missingChecks(session, format) {
  return FILLING_CHECKS
    .filter((c) => !c.format || c.format === format)
    .filter((c) => session[c.field] !== true)
    .map((c) => c.label);
}

// One overview row per filling session.
// ctx: { articles: Map id → article, batches: Map id → batch,
//        recipes: Map id → recipe, breweries: Map id → brewery,
//        users: Map id → user, hbts: Map id → batch_hbt, tanks: Map id → tank,
//        products: Map id → product, productDefaults: Map recipe_group_id → product_id }
// Beer = the session's product, else the recipe's default product (Products
// page), else the recipe name (flagged). Client = the session's client, else
// the product's, else the recipe's brewery. Reported by = the session's
// reported_by, else whoever booked the first article.
function buildSessionRows(sessions, sessionArticles, ctx) {
  const linesBySession = new Map();
  sessionArticles.forEach((l) => {
    if (!linesBySession.has(l.filling_session_id)) linesBySession.set(l.filling_session_id, []);
    linesBySession.get(l.filling_session_id).push(l);
  });
  return sessions.map((s) => {
    const batch = ctx.batches.get(s.batch_id) || {};
    const recipe = ctx.recipes.get(batch.recipe_id) || null;
    const products = ctx.products || new Map();
    const defaults = ctx.productDefaults || new Map();
    let product = s.product_id ? products.get(s.product_id) || null : null;
    const productFrom = product ? 'session' : null;
    if (!product && recipe && defaults.has(recipe.recipe_group_id)) product = products.get(defaults.get(recipe.recipe_group_id)) || null;
    const breweryId = s.brewery_id || (product && product.brewery_id) || (recipe && recipe.brewery_id) || null;
    const brewery = breweryId ? ctx.breweries.get(breweryId) : null;
    const hbt = ctx.hbts.get(s.batch_hbt_id);
    const tank = hbt ? ctx.tanks.get(hbt.tank_id) : null;
    const units = {};
    const litresByColumn = {};
    const litresByFormat = {};
    const notes = [];
    const comments = [];
    let reporter = null;
    let litres = 0;
    let firstLine = null;
    (linesBySession.get(s.id) || []).forEach((line) => {
      const article = ctx.articles.get(line.article_id);
      const qty = Number(line.quantity) || 0;
      if (line.comment && line.comment.trim()) comments.push(line.comment.trim());
      if (!article || !qty) return;
      const col = columnFor(article);
      const l = qty * Number(article.liters_per_unit);
      units[col.key] = (units[col.key] || 0) + qty;
      litresByColumn[col.key] = (litresByColumn[col.key] || 0) + l;
      litresByFormat[col.format] = (litresByFormat[col.format] || 0) + l;
      litres += l;
      const variant = articleVariant(article);
      if (variant) notes.push(`${qty.toLocaleString('en-GB')}x ${variant} ${col.label}`);
      if (!firstLine || line.id < firstLine.id) firstLine = line;
    });
    // The person who booked the articles in = who did the filling report.
    if (s.reported_by) reporter = ctx.users.get(s.reported_by) || null;
    else if (firstLine && firstLine.created_by) reporter = ctx.users.get(firstLine.created_by) || null;
    const formats = Object.keys(litresByFormat);
    const mainFormat = s.package_format
      || formats.sort((a, b) => litresByFormat[b] - litresByFormat[a])[0] || null;
    const missing = missingChecks(s, mainFormat);
    const week = isoWeek(s.filling_date);
    const warnings = [];
    if (!litres) warnings.push('No articles booked in the filling report');
    if (!recipe) warnings.push('No recipe linked');
    if (recipe && !product) warnings.push('No product: recipe name shown (set a default product for the recipe on the Products page)');
    if ((recipe || product) && !brewery) warnings.push('No client');
    return {
      sessionId: s.id,
      batchId: s.batch_id,
      date: s.filling_date,
      week: week.week,
      weekKey: week.key,
      year: week.year,
      batchNumber: batch.batch_number || '?',
      tank: tank ? (tank.number ?? tank.code) : null,
      beer: product ? product.name : (recipe && recipe.name) || batch.name || '?',
      productId: product ? product.id : null,
      productFrom: product ? productFrom || 'default' : null,
      recipeName: recipe ? recipe.name : null,
      recipeId: recipe ? recipe.id : null,
      bestBefore: s.best_before_date || null,
      client: brewery ? brewery.name : null,
      format: mainFormat,
      units,
      litresByColumn,
      litresByFormat,
      hl: litres / 100,
      missingChecks: missing,
      checksDone: missing.length === 0,
      mdrankDone: !!batch.mdrank_processed_at,
      reportedBy: reporter ? (reporter.initials || reporter.name) : null,
      reportedByName: reporter ? reporter.name : null,
      note: [s.comment && s.comment.trim()].filter(Boolean).concat(notes, comments).join('; '),
      warnings,
      source: 'app',
    };
  });
}

// Totals over rows: HL per column, per format, per week; counts.
function summarise(rows) {
  const byColumn = {};
  const unitsByColumn = {};
  const byFormat = {};
  const byWeek = new Map();
  let hl = 0;
  rows.forEach((r) => {
    hl += r.hl;
    Object.entries(r.litresByColumn).forEach(([k, l]) => { byColumn[k] = (byColumn[k] || 0) + l / 100; });
    Object.entries(r.units).forEach(([k, u]) => { unitsByColumn[k] = (unitsByColumn[k] || 0) + u; });
    Object.entries(r.litresByFormat).forEach(([k, l]) => { byFormat[k] = (byFormat[k] || 0) + l / 100; });
    if (!byWeek.has(r.weekKey)) byWeek.set(r.weekKey, { key: r.weekKey, year: r.year, week: r.week, hl: 0, byFormat: {} });
    const w = byWeek.get(r.weekKey);
    w.hl += r.hl;
    Object.entries(r.litresByFormat).forEach(([k, l]) => { w.byFormat[k] = (w.byFormat[k] || 0) + l / 100; });
  });
  return {
    hl,
    sessions: rows.length,
    batches: new Set(rows.map((r) => r.batchNumber)).size,
    days: new Set(rows.map((r) => r.date)).size,
    byColumn,
    unitsByColumn,
    byFormat,
    weeks: [...byWeek.values()].sort((a, b) => a.key.localeCompare(b.key)),
    withWarnings: rows.filter((r) => r.warnings.length).length,
    checksOpen: rows.filter((r) => !r.checksDone).length,
  };
}

// Columns that have a value in any row, in overview order (extra sizes last).
function usedColumns(rows) {
  const keys = new Set();
  rows.forEach((r) => Object.keys(r.units).forEach((k) => keys.add(k)));
  const fixed = OVERVIEW_COLUMNS.filter((c) => keys.has(c.key));
  const extra = [...keys].filter((k) => !OVERVIEW_COLUMNS.some((c) => c.key === k)).sort()
    .map((k) => { const [format, l] = k.split('_'); return { key: k, format, label: `${l} L`, extra: true }; });
  return fixed.concat(extra);
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    OVERVIEW_COLUMNS, OVERVIEW_FORMATS, FILLING_CHECKS,
    columnFor, articleVariant, isoWeek, missingChecks, buildSessionRows, summarise, usedColumns,
  };
}
