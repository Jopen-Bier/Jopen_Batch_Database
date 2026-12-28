// ============================================================================
// batch-stages.js — stages of a batch and the list logic of the batch-report
// navigation pages (all-batches.html, active-batches.html).
//
// The stage itself is derived in the database (view batch_stages,
// docs/batch-report/business-rules.md); this module only labels, groups,
// filters and sorts. Loaded in the browser (<script src="batch-stages.js">)
// and in Node (tests/batch-stages.test.js).
// ============================================================================

// Stage codes in process order, as returned by batch_stages.stage.
// pill = [background, text colour] (mockup AllBatches).
const BATCH_STAGES = [
  { code: 'raw',          label: 'Raw material preparation', short: 'Raw mat.',     pill: ['#f1eee5', '#6b6355'] },
  { code: 'brewing',      label: 'Brewing',                  short: 'Brewing',      pill: ['#fdf1d8', '#7a4f17'] },
  { code: 'fermentation', label: 'Fermentation',             short: 'Fermentation', pill: ['#fbe3c8', '#7a4011'] },
  { code: 'lagering',     label: 'Lagering',                 short: 'Lagering',     pill: ['#dde7f0', '#244766'] },
  { code: 'barrel',       label: 'On barrels',               short: 'Barrels',      pill: ['#ead9c6', '#5a3a1c'] },
  { code: 'hbt',          label: 'HBT',                      short: 'HBT',          pill: ['#e3def0', '#3f2f6b'] },
  { code: 'filling',      label: 'Filling',                  short: 'Filling',      pill: ['#d6ebe6', '#1f5448'] },
  { code: 'filled',       label: 'Filled',                   short: 'Filled',       pill: ['#e1ead9', '#33473a'] },
  { code: 'closed',       label: 'Closed',                   short: 'Closed',       pill: ['#33473a', '#ffffff'] },
];

// Blocks on Active batches, top to bottom. Cellar holds two stages.
const ACTIVE_SECTIONS = [
  { key: 'raw',     title: 'Raw material preparation', stages: ['raw'],
    rule: 'Batch created · not brewed yet' },
  { key: 'brewing', title: 'Brewing', stages: ['brewing'],
    rule: 'Brew 1 has started · until the last brew is done' },
  // jkGroup: beers in a Jopenkerk tank get their own group, fermentation and lagering together (Jaap, 28-12)
  { key: 'cellar',  title: 'Cellar', stages: ['fermentation', 'lagering'], jkGroup: true,
    rule: 'Last brew done · until Processing has a date; partly processed: also here until “GLT empty?” is Yes' },
  { key: 'hbt',     title: 'HBT', stages: ['hbt'],
    rule: 'Processing has a date · until the first filling input; filled from several HBTs: also here until every HBT is finished' },
  { key: 'filling', title: 'Filling', stages: ['filling'],
    rule: 'First filling input · until every HBT is finished' },
  { key: 'filled',  title: 'Filled', stages: ['filled'],
    rule: 'All HBTs finished, or the whole batch transferred · until the filling report is checked and processed in MDrank, or all 3 documents are uploaded' },
  { key: 'barrel',  title: 'On barrels', stages: ['barrel'],
    rule: 'Tagged “To barrels” · until Processing has a date' },
];

function stageInfo(code) {
  return BATCH_STAGES.find((s) => s.code === code) || { code, label: code || '—', short: code || '—', pill: ['#f1eee5', '#6b6355'] };
}

function stageOrder(code) {
  const i = BATCH_STAGES.findIndex((s) => s.code === code);
  return i < 0 ? BATCH_STAGES.length : i;
}

/** Year of a batch from its number: '26346' → 2026. Unknown format → null. */
function batchYear(batchNumber) {
  const m = /^(\d{2})\d{3,}$/.exec(String(batchNumber || '').trim());
  return m ? 2000 + Number(m[1]) : null;
}

/** Number in a tank code: 'GLT21' → 21, 'HBT 12' → 12; no tank → null. */
function tankNumber(code) {
  const m = /\d+/.exec(String(code || ''));
  return m ? Number(m[0]) : null;
}

/**
 * Tank badge on a tile (Jaap, 08-12): 'HBT12 · HBT14' as is; three or more
 * different tanks become 'HBT+' with the list as tooltip. A tank used twice
 * ('HBT18 · HBT18') is shown once. { text, title } (title '' = no tooltip).
 */
function tankBadge(code) {
  const tanks = [...new Set(String(code || '').split(/\s*[·,]\s*/).filter(Boolean))];
  if (tanks.length <= 2) return { text: tanks.join(' · '), title: '' };
  return { text: 'HBT+', title: `${tanks.length} HBTs: ${tanks.join(' · ')}` };
}

/** 'v15.3' from the recipe's version columns. */
function versionText(major, minor) {
  return `v${major ?? 1}.${minor ?? 0}`;
}

/**
 * One list row from a `batches` row (with embedded `recipes`) and its
 * `batch_stages` row. All later screens can add fields here.
 */
function toBatchRow(batch, stageRow) {
  const recipe = batch.recipes || {};
  return {
    id: batch.id,
    batchNumber: batch.batch_number,
    name: batch.name || recipe.name || '',
    version: versionText(recipe.version_major, recipe.version_minor),
    versionSort: (recipe.version_major ?? 1) * 1000 + (recipe.version_minor ?? 0),
    // where the beer is now: the location of its tank (lager tank, else fermentation tank);
    // no tank yet: the recipe's brewhouse. A JK beer moved to the Waarderpolder counts as WP (28-12).
    location: ((batch.lt_tank || batch.glt_tank) && (batch.lt_tank || batch.glt_tank).location) || recipe.location || null,
    brewCount: batch.brew_count,
    orderPickingDate: batch.order_picking_date || null,
    orderPickingComplete: !!batch.order_picking_completed_at,
    stage: (stageRow && stageRow.stage) || 'raw',
    startDate: (stageRow && stageRow.start_date) || null,
    endDate: (stageRow && stageRow.end_date) || null,
    brewsPlanned: (stageRow && stageRow.brews_planned) || 0,
    brewsStarted: (stageRow && stageRow.brews_started) || 0,
    brewsEnded: (stageRow && stageRow.brews_ended) || 0,
    lastBrewEndedAt: (stageRow && stageRow.last_brew_ended_at) || null,
    timeZero: (stageRow && stageRow.time_zero) || null,
    cellarStepsTotal: (stageRow && stageRow.cellar_steps_total) || 0,
    cellarStepsDone: (stageRow && stageRow.cellar_steps_done) || 0,
    nextCellarStep: (stageRow && stageRow.next_cellar_step) || null,
    hbtsTotal: (stageRow && stageRow.hbts_total) || 0,
    hbtsReleased: (stageRow && stageRow.hbts_released) || 0,
    hbtCodes: (stageRow && stageRow.hbt_codes) || null,
    hbtFormats: (stageRow && stageRow.hbt_formats) || [],
    hbtsFinished: (stageRow && stageRow.hbts_finished) || 0,
    filledVolumeHl: (stageRow && stageRow.filled_volume_hl) ?? null,
    documentsUploaded: (stageRow && stageRow.documents_uploaded) || 0,
    otherDocuments: (stageRow && stageRow.other_documents) || 0,
    emptiedAt: (stageRow && stageRow.emptied_at) || null,
    fillingReportChecked: !!(stageRow && stageRow.filling_report_checked_at),
    mdrankProcessed: !!(stageRow && stageRow.mdrank_processed_at),
    // the tank the beer is in: the lager tank once it is pushed over, else the fermentation tank
    // (from HBT on: the bright beer tanks)
    tankCode: (['hbt', 'filling', 'filled'].includes(stageRow && stageRow.stage) && stageRow.hbt_codes)
      || (batch.lt_tank && batch.lt_tank.code) || (batch.glt_tank && batch.glt_tank.code) || null,
    cellarTankCode: (batch.lt_tank && batch.lt_tank.code) || (batch.glt_tank && batch.glt_tank.code) || null,
    gltEmpty: batch.glt_empty ?? null,   // "GLT empty?" on Processing: true / false / not answered
    attention: [],    // "!" reasons; rules still to be agreed (open-questions #1)
  };
}

function matchesLocation(row, location) {
  return !location || row.location === location;
}

function matchesSearch(row, q, withTank) {
  const needle = String(q || '').trim().toLowerCase();
  if (!needle) return true;
  const hay = [row.batchNumber, row.name, withTank ? row.tankCode : ''].join(' ').toLowerCase();
  return hay.includes(needle);
}

/**
 * All batches: filter on search text (batch number, name), stage, year
 * (number) and location ('wp' / 'jk'); empty filters are ignored.
 */
function filterBatches(rows, { q = '', stage = '', year = null, location = '' } = {}) {
  return rows.filter((r) =>
    matchesSearch(r, q, false) &&
    (!stage || r.stage === stage) &&
    (!year || batchYear(r.batchNumber) === Number(year)) &&
    matchesLocation(r, location));
}

const SORT_KEYS = {
  batchNumber: (r) => r.batchNumber,
  name: (r) => r.name.toLowerCase(),
  version: (r) => r.versionSort,
  stage: (r) => stageOrder(r.stage),
  startDate: (r) => r.startDate || '9999',
  endDate: (r) => r.endDate || '9999',
};

/** Sorted copy; dir 1 = ascending, -1 = descending. Ties: newest batch first. */
function sortBatches(rows, key = 'batchNumber', dir = -1) {
  const k = SORT_KEYS[key] || SORT_KEYS.batchNumber;
  return rows.slice().sort((a, b) => {
    const x = k(a), y = k(b);
    const c = x < y ? -1 : x > y ? 1 : 0;
    return c * dir || String(b.batchNumber).localeCompare(String(a.batchNumber));
  });
}

/** Active batches order: tank number, batches without a tank last, then batch number. */
function compareByTank(a, b) {
  const ta = tankNumber(a.tankCode), tb = tankNumber(b.tankCode);
  if (ta !== tb) {
    if (ta === null) return 1;
    if (tb === null) return -1;
    return ta - tb;
  }
  return String(a.batchNumber).localeCompare(String(b.batchNumber));
}

/**
 * Stages a batch also shows in on Active batches, next to its own (Jaap, 08-12):
 * - partly processed: in HBT or Filling while "GLT empty?" is not Yes → also
 *   Lagering (answering Yes moves it out);
 * - filled from several HBTs: in Filling while not every HBT is finished →
 *   also HBT.
 * Filled batches are left out (older batches never answered "GLT empty?").
 */
function alsoInStages(row) {
  const also = [];
  if ((row.stage === 'hbt' || row.stage === 'filling') && row.gltEmpty !== true) also.push('lagering');
  if (row.stage === 'filling' && (row.hbtsTotal || 0) > 1 && (row.hbtsFinished || 0) < row.hbtsTotal) also.push('hbt');
  return also;
}

/** The rows shown in one stage: its own batches plus those that also show there (alsoIn set). */
function rowsInStage(rows, code) {
  return rows.flatMap((r) => (r.stage === code ? [r]
    : alsoInStages(r).includes(code) ? [{ ...r, alsoIn: code, tankCode: code === 'lagering' ? (r.cellarTankCode || r.tankCode) : r.tankCode }] : []));
}

/**
 * Active batches: rows grouped into ACTIVE_SECTIONS (closed batches left out).
 * Filters: search (beer, batch, tank), location, attentionOnly.
 * Section counts are after filtering; `summary` counts per stage use the
 * location filter only, like the mockup.
 */
function groupActiveBatches(rows, { q = '', location = '', attentionOnly = false, stages = [] } = {}) {
  const active = rows.filter((r) => r.stage !== 'closed' && matchesLocation(r, location));
  const visible = active.filter((r) => matchesSearch(r, q, true) && (!attentionOnly || r.attention.length > 0));
  // stage pills (Jaap, 23-10): none chosen = every block; else only the chosen
  // stages (a block with several stages, Cellar, keeps only the chosen ones)
  const chosen = (code) => !stages.length || stages.includes(code);
  const sections = ACTIVE_SECTIONS.filter((sec) => sec.stages.some(chosen)).map((sec) => {
    const codes = sec.stages.filter(chosen);
    const jk = sec.jkGroup && location !== 'wp';
    const groups = codes.map((code) => {
      const items = rowsInStage(visible, code).filter((r) => !(jk && r.location === 'jk')).sort(compareByTank);
      return { stage: code, label: sec.stages.length > 1 ? stageInfo(code).label : '', items };
    });
    // Jopenkerk first: its few tanks hold fermenting and lagering beer together
    if (jk) groups.unshift({ stage: 'jk', label: 'Jopenkerk', items: codes.flatMap((code) => rowsInStage(visible, code)).filter((r) => r.location === 'jk').sort(compareByTank) });
    if (jk && location === 'jk') groups.splice(1);   // JK filter: only the Jopenkerk group
    const items = groups.flatMap((g) => g.items);
    return { ...sec, groups, count: items.length, attentionCount: items.filter((r) => r.attention.length).length };
  });
  const summary = BATCH_STAGES.filter((s) => s.code !== 'closed')
    .map((s) => ({ stage: s.code, label: s.short, count: rowsInStage(active, s.code).length, on: stages.includes(s.code) }));
  return {
    sections,
    summary,
    total: active.length,
    attentionTotal: active.filter((r) => r.attention.length).length,
  };
}

/** 'dd-mm' for a yyyy-mm-dd date. */
function dayMonth(isoDate) {
  const m = /^\d{4}-(\d{2})-(\d{2})/.exec(String(isoDate || ''));
  return m ? `${m[2]}-${m[1]}` : '';
}

/**
 * The two status lines of an Active batches tile: { line1, line2, isOk,
 * progress } (progress 0–1 for the bar, or null). Stages without data yet get
 * their lines in the phase that creates their tables.
 */
function tileLines(row, now = new Date()) {
  if (row.alsoIn === 'lagering') {
    return {
      line1: `Partly processed · now ${stageInfo(row.stage).label}`,
      line2: row.gltEmpty === false ? 'GLT not empty' : 'GLT empty? not answered yet',
      isOk: false,
      progress: null,
    };
  }
  if (row.alsoIn === 'hbt') {
    const total = row.hbtsTotal || 0, finished = row.hbtsFinished || 0;
    return {
      line1: `Filling started · ${tankBadge(row.hbtCodes).text || 'HBTs'}`,
      line2: `${total - finished} of ${total} HBTs not finished`,
      isOk: false,
      progress: total ? Math.min(1, finished / total) : null,
    };
  }
  if (row.stage === 'raw') {
    return {
      line1: row.orderPickingDate ? `Order picking ${dayMonth(row.orderPickingDate)}` : 'No order picking date',
      line2: row.orderPickingComplete ? '✓ Picked' : 'Not picked yet',
      isOk: row.orderPickingComplete,
      progress: null,
    };
  }
  if (row.stage === 'brewing') {
    const planned = row.brewsPlanned || 0, ended = row.brewsEnded || 0;
    const busy = (row.brewsStarted || 0) > ended;
    return {
      line1: `Brew ${ended} / ${planned}`,
      line2: busy ? `Brewing: brew ${ended + 1}` : `Next: brew ${ended + 1}`,
      isOk: false,
      progress: planned ? Math.min(1, ended / planned) : null,
    };
  }
  if (row.stage === 'fermentation' || row.stage === 'lagering') {
    const total = row.cellarStepsTotal || 0, done = row.cellarStepsDone || 0;
    const days = row.timeZero ? (new Date(now) - new Date(row.timeZero)) / 86400000 : null;
    const allDone = total > 0 && done >= total;
    return {
      line1: [days !== null ? `Day ${Math.max(0, days).toFixed(1)}` : null, total ? `tasks ${done}/${total}` : 'no cellar plan'].filter(Boolean).join(' · '),
      line2: allDone ? '✓ All tasks done' : row.nextCellarStep ? `Next: ${row.nextCellarStep}` : '',
      isOk: allDone,
      progress: total ? Math.min(1, done / total) : null,
    };
  }
  if (row.stage === 'hbt') {
    const total = row.hbtsTotal || 0, released = row.hbtsReleased || 0;
    const allReleased = total > 0 && released >= total;
    return {
      line1: total ? formatsText(row.hbtFormats) : 'No HBT yet',
      line2: allReleased ? '✓ Released' : `${released}/${total} released`,
      isOk: allReleased,
      progress: null,
    };
  }
  // Filling and Filled tiles also count the documents (Documentation tab).
  const docs = () => {
    const n = row.documentsUploaded || 0, total = BATCH_DOCUMENT_TYPES.length;
    const other = row.otherDocuments ? ` · +${row.otherDocuments} other` : '';
    return { line3: `${n >= total ? '✓ ' : ''}Documents ${n}/${total}${other}`, line3Ok: n >= total };
  };
  if (row.stage === 'filling') {
    const total = row.hbtsTotal || 0, finished = row.hbtsFinished || 0;
    return {
      line1: formatsText(row.hbtFormats),
      line2: `${finished}/${total} HBT finished`,
      isOk: false,
      progress: total ? Math.min(1, finished / total) : null,
      ...docs(),
    };
  }
  if (row.stage === 'barrel') {
    const days = row.timeZero ? (new Date(now) - new Date(row.timeZero)) / 86400000 : null;
    return {
      line1: days !== null ? `Day ${Math.max(0, days).toFixed(0)}` : 'On barrels',
      line2: row.nextCellarStep ? `Next: ${row.nextCellarStep}` : '',
      isOk: false,
      progress: null,
    };
  }
  if (row.stage === 'filled') {
    const hl = Number(row.filledVolumeHl);
    const checks = [row.fillingReportChecked && 'checked', row.mdrankProcessed && 'MDrank'].filter(Boolean);
    return {
      line1: row.emptiedAt && !row.hbtsTotal ? 'Whole batch transferred'
        : Number.isFinite(hl) && row.filledVolumeHl !== null ? `${hl.toLocaleString('en-GB', { maximumFractionDigits: 1 })} hl packaged` : 'Packaged',
      line2: checks.length ? `Filling report: ✓ ${checks.join(' · ✓ ')}` : 'Filling report to check',
      isOk: false,
      progress: null,
      ...docs(),
    };
  }
  return { line1: stageInfo(row.stage).label, line2: '', isOk: false, progress: null };
}

// Tabs in order; page = null until the phase that builds it.
const BATCH_TABS = [
  { key: 'overview', label: 'Overview', page: 'batch-overview.html' },
  { key: 'brewing', label: 'Brewing', page: 'batch-brewing.html' },
  { key: 'fermentation', label: 'Fermentation log', page: 'batch-fermentation.html' },
  { key: 'processing', label: 'Processing', page: 'batch-processing.html' },
  { key: 'filling', label: 'Filling', page: 'batch-filling.html' },
  { key: 'filling-report', label: 'Filling report', page: 'batch-filling-report.html' },
  { key: 'quality', label: 'Quality', page: 'batch-quality.html' },
  { key: 'documentation', label: 'Documentation', page: 'batch-documentation.html' },
];

/** Link to a batch tab, e.g. batchTabHref('overview', 12). */
function batchTabHref(tabKey, batchId) {
  const tab = BATCH_TABS.find((t) => t.key === tabKey);
  return tab && tab.page ? `${tab.page}?id=${batchId}` : null;
}

// The tab a batch opens on from a list: the tab of its current stage once
// that tab exists, else the Overview.
const STAGE_TABS = { brewing: 'brewing', fermentation: 'fermentation', lagering: 'fermentation', barrel: 'fermentation', hbt: 'processing', filling: 'filling', filled: 'filling-report' };

// Documents uploaded on the Documentation tab (batch_documents.document_type),
// one file each; 'other' documents (any number) come on top.
const BATCH_DOCUMENT_TYPES = [
  { code: 'production_order', label: 'Production order' },
  { code: 'filling_order', label: 'Filling order' },
  { code: 'filling_report', label: 'Filling report' },
];

// Package formats of an HBT (batch_hbts.intended_formats), in this order.
const PACKAGE_FORMATS = [
  { code: 'bottle', label: 'Bottle' },
  { code: 'can', label: 'Can' },
  { code: 'keg', label: 'Keg' },
  { code: 'tank', label: 'Tank' },   // tank beer in a transport tank (TT60, TTxx), measured like a keg; not offered on a normal HBT
];

/** 'Bottle + Keg' from ['keg', 'bottle']. */
function formatsText(formats) {
  const set = new Set(formats || []);
  return PACKAGE_FORMATS.filter((f) => set.has(f.code)).map((f) => f.label).join(' + ') || '—';
}
/**
 * Name of an HBT of a batch: the tank code; when the batch uses the tank
 * more than once (filled, emptied and filled again over the processing
 * days; Jaap, 21-10) the day it was filled is added, "HBT16 · 01-10", with
 * "(2)" for a second fill on the same day and "(fill 2)" without a day.
 * hbts = the batch's batch_hbts rows, tankCode(id) = the tank's code,
 * filledOn(hbt) = 'YYYY-MM-DD' or null (processing.js hbtFilledOn).
 */
function hbtLabel(hbt, hbts, tankCode, filledOn) {
  const code = tankCode(hbt.tank_id);
  const same = hbts.filter((h) => h.tank_id === hbt.tank_id)
    .sort((a, b) => (a.sort_order || 0) - (b.sort_order || 0) || a.id - b.id);
  if (same.length < 2) return code;
  const n = same.findIndex((h) => h.id === hbt.id) + 1;
  const day = filledOn ? filledOn(hbt) : null;
  if (!day) return `${code} (fill ${n})`;
  const sameDay = same.filter((h) => filledOn(h) === day);
  const nth = sameDay.length > 1 ? ` (${sameDay.findIndex((h) => h.id === hbt.id) + 1})` : '';
  return `${code} · ${day.slice(8, 10)}-${day.slice(5, 7)}${nth}`;
}

function batchHref(stage, batchId) {
  return batchTabHref(STAGE_TABS[stage], batchId) || batchTabHref('overview', batchId);
}

// Progress strip on the batch tabs: one step per process tab.
const PROGRESS_STEPS = [
  { key: 'brewing', label: 'Brewing', stages: ['brewing'] },
  { key: 'fermentation', label: 'Fermentation & lagering', stages: ['fermentation', 'lagering'] },
  { key: 'processing', label: 'Processing', stages: ['hbt'] },
  { key: 'filling', label: 'Filling', stages: ['filling'] },
  { key: 'filling-report', label: 'Filling report', stages: ['filled'] },
];

/** [{ key, label, state: 'done'|'now'|'todo' }] for the stage of a batch. */
function progressSteps(stage) {
  const current = stageOrder(stage);
  return PROGRESS_STEPS.map((step) => {
    const first = stageOrder(step.stages[0]);
    const last = stageOrder(step.stages[step.stages.length - 1]);
    const state = current > last ? 'done' : current >= first ? 'now' : 'todo';
    return { key: step.key, label: step.label, state };
  });
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    BATCH_TABS, batchTabHref, batchHref, PACKAGE_FORMATS, BATCH_DOCUMENT_TYPES, formatsText, hbtLabel,
    BATCH_STAGES, ACTIVE_SECTIONS,
    stageInfo, stageOrder, batchYear, tankNumber, tankBadge, versionText, toBatchRow,
    filterBatches, sortBatches, compareByTank, groupActiveBatches, alsoInStages, rowsInStage, dayMonth, tileLines,
    PROGRESS_STEPS, progressSteps,
  };
}
