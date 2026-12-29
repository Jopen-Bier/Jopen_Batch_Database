// Lab module: import of the Excel "Metingen" sheet (Control Charts 2026), and
// of the micro workbook's Metingen sheet (Control Chart Micro): microToSamples().
//
// metingenToSamples() turns the sheet's rows into lab_samples with their
// lab_results. Pure, so it runs in the browser (Lab › Excel import) and in
// Node (tests/lab-import.test.js).
//
// - Only rows whose batch is in JERP are imported; the rest are listed as
//   skipped, with the reason.
// - Each row keeps the limits it was judged against in Excel (target and the
//   min / max columns), so a later change of the spec bible does not rewrite
//   history.
// - O2 and CO2 have a "1e" and a "mid" reading in one row: the mid reading
//   becomes a second sample of the same row.
// - import_ref is the key of a row, so a second import of the same (longer)
//   file skips what is already in.

// Wrapped, so its helpers do not clash with the page's own (timeText, isNum).
const LabImport = (() => {

// Columns of the Metingen sheet, 0-based (row 2 holds the headers).
const MET = {
  beer: 0, brewery: 1, batch: 2, location: 3, note: 4, hbt: 5, time: 6,
  sampleDate: 8, measureDate: 9,
  adf: 11,
  alcohol: 12, alcoholTarget: 13, alcoholMinMax: 113,
  finalExtract: 16, finalExtractTarget: 17, finalExtractMinMax: 117,
  originalExtract: 20, originalExtractTarget: 21, originalExtractMinMax: 121,
  ph: 24, phTarget: 25, phMinMax: 125,
  haze: 31, hazeTarget: 33, hazeMinMax: 129,
  color: 39, colorTarget: 40, colorMinMax: 133,
  bitterness: 46, bitternessTarget: 47, bitternessMinMax: 137,
  foam: 53, foamTarget: 54, foamMinMax: 141,
  taste: 57, tasteComment: 58,
  hsoFirst: 61, hsoMid: 62, hsoTarget: 63,
  doFirst: 64, doMid: 65, doTarget: 66,
  tpoFirst: 67, tpoMid: 68, tpoTarget: 69,
  co2First: 73, co2Mid: 74, co2Target: 75, co2MinMax: 145,
  sulphite: 78, sulphiteTarget: 80,
  nagardo: 81, nagardoTarget: 82,
  gluten: 83, glutenTarget: 84,
  category: 92,
};
const MET_HEADER_ROWS = 2;

const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const num = (v) => {
  if (isNum(v)) return v;
  if (typeof v === 'string' && v.trim() !== '') {
    const n = Number(v.trim().replace(',', '.'));
    return Number.isFinite(n) ? n : null;
  }
  return null;
};
const text = (v) => {
  if (v === null || v === undefined) return '';
  if (v instanceof Date) return dayText(v);
  return String(v).replace(/\s+/g, ' ').trim();
};
const pad = (n) => String(n).padStart(2, '0');
// Excel dates come in as UTC midnight: read the day in UTC.
const dayText = (d) => `${d.getUTCFullYear()}-${pad(d.getUTCMonth() + 1)}-${pad(d.getUTCDate())}`;

/** "8:05", a time cell (1899-12-30T08:05Z) or a fraction of a day → "08:05", else null. */
function timeText(v) {
  if (v instanceof Date) return `${pad(v.getUTCHours())}:${pad(v.getUTCMinutes())}`;
  if (isNum(v) && v >= 0 && v < 1) { const m = Math.round(v * 1440); return `${pad(Math.floor(m / 60))}:${pad(m % 60)}`; }
  const m = /^(\d{1,2})[:.](\d{2})/.exec(text(v));
  return m && Number(m[1]) < 24 ? `${pad(Number(m[1]))}:${m[2]}` : null;
}

/** A local date and time (Europe/Amsterdam in the brewery) as an ISO timestamp. */
function localIso(day, time) {
  const [y, mo, d] = day.split('-').map(Number);
  const [h, mi] = (time || '12:00').split(':').map(Number);
  return new Date(y, mo - 1, d, h, mi).toISOString();
}

/**
 * Where a row was sampled: stage, tank code, package. Location text first
 * ("HBT 17", "LT 55", "Blik 0,33cl"), the "Locatie Categorie" column second.
 */
function metingenPlace(location, note, hbtNumber, category) {
  const loc = text(location), n = text(note).toLowerCase();
  const tank = (prefix, nr) => `${prefix}${Number(nr)}`;
  const packageFromNote = /blik/.test(n) ? 'can' : /fles/.test(n) ? 'bottle' : /\b(vat|fust|keg)\b/.test(n) ? 'keg' : null;
  const hbtTank = isNum(num(hbtNumber)) ? tank('HBT', num(hbtNumber)) : null;
  let m;
  if (/^blik/i.test(loc)) return { stage: 'end_product', tank: hbtTank, package_type: 'can' };
  if (/^fles/i.test(loc)) return { stage: 'end_product', tank: hbtTank, package_type: 'bottle' };
  if (/^fust/i.test(loc)) return { stage: 'end_product', tank: hbtTank, package_type: 'keg' };
  if ((m = /^hbt\s*(\d+)/i.exec(loc))) return { stage: 'hbt', tank: tank('HBT', m[1]), package_type: packageFromNote };
  // GLT and LT are both "cellar": a sample does not say whether the beer is fermenting or lagering.
  if ((m = /^glt\s*(\d+)/i.exec(loc))) return { stage: 'cellar', tank: tank('GLT', m[1]), package_type: null };
  if ((m = /^lt\s*(\d+)/i.exec(loc))) return { stage: 'cellar', tank: tank('LT', m[1]), package_type: null };
  if ((m = /^tt\s*(\d+)/i.exec(loc))) return { stage: 'processing', tank: tank('TT', m[1]), package_type: null };
  if (/^brouwsel/i.test(loc)) return { stage: 'cellar', tank: null, package_type: null };
  if (/^(na pasteur|cube)/i.test(loc)) return { stage: 'end_product', tank: hbtTank, package_type: null };
  if (/^processing/i.test(loc)) return { stage: 'processing', tank: null, package_type: null };
  const byCategory = {
    afvullen: 'end_product', helderbiertank: 'hbt', lagertank: 'cellar', '(gist)lagertank': 'cellar',
    brouwen: 'cellar', verwerking: 'processing', barrelroom: 'cellar',
  };
  const cat = text(category).toLowerCase().replace(/\s+jk$/, '');
  if (byCategory[cat]) return { stage: byCategory[cat], tank: null, package_type: cat === 'afvullen' ? packageFromNote : null };
  return null;
}

/**
 * Limits of one value. minMax: the four Excel columns Control min, Control
 * max, Tol min, Tol max. Foam has a lower limit only.
 */
function metingenLimits(row, targetCol, minMaxCol, lowerOnly = false) {
  const target = num(row[targetCol]);
  if (minMaxCol === undefined) return { target, tl_low: null, cl_low: null, cl_high: null, tl_high: null };
  const [cMin, cMax, tMin, tMax] = [0, 1, 2, 3].map(i => num(row[minMaxCol + i]));
  if (lowerOnly) {
    return { target, cl_low: cMin, tl_low: isNum(tMin) && tMin > 0 ? tMin : null, cl_high: null, tl_high: null };
  }
  return { target, cl_low: cMin, cl_high: cMax, tl_low: tMin, tl_high: tMax };
}
// Oxygen, nagardo, gluten, sulphite: the "target" is the maximum.
const maxOnly = (row, col) => ({ target: null, tl_low: null, cl_low: null, cl_high: null, tl_high: num(row[col]) });

/** The values of a row: [code, value_number, value_bool, limits, comment] per parameter, first and mid. */
function metingenValues(row) {
  const first = [], mid = [];
  const add = (list, code, value, limits) => { if (isNum(num(value))) list.push({ code, value_number: num(value), limits }); };
  add(first, 'adf', row[MET.adf], null);
  add(first, 'alcohol', row[MET.alcohol], metingenLimits(row, MET.alcoholTarget, MET.alcoholMinMax));
  add(first, 'final_extract', row[MET.finalExtract], metingenLimits(row, MET.finalExtractTarget, MET.finalExtractMinMax));
  add(first, 'original_extract', row[MET.originalExtract], metingenLimits(row, MET.originalExtractTarget, MET.originalExtractMinMax));
  add(first, 'ph', row[MET.ph], metingenLimits(row, MET.phTarget, MET.phMinMax));
  add(first, 'turbidity_lab', row[MET.haze], metingenLimits(row, MET.hazeTarget, MET.hazeMinMax));
  add(first, 'color', row[MET.color], metingenLimits(row, MET.colorTarget, MET.colorMinMax));
  add(first, 'bitterness', row[MET.bitterness], metingenLimits(row, MET.bitternessTarget, MET.bitternessMinMax));
  add(first, 'foam', row[MET.foam], metingenLimits(row, MET.foamTarget, MET.foamMinMax, true));
  for (const [code, f, m, t] of [['headspace_o2', MET.hsoFirst, MET.hsoMid, MET.hsoTarget],
    ['dissolved_o2', MET.doFirst, MET.doMid, MET.doTarget], ['tpo', MET.tpoFirst, MET.tpoMid, MET.tpoTarget]]) {
    add(first, code, row[f], maxOnly(row, t));
    add(mid, code, row[m], maxOnly(row, t));
  }
  const co2 = metingenLimits(row, MET.co2Target, MET.co2MinMax);
  add(first, 'co2', row[MET.co2First], co2);
  add(mid, 'co2', row[MET.co2Mid], co2);
  add(first, 'sulphite', row[MET.sulphite], maxOnly(row, MET.sulphiteTarget));
  add(first, 'nagardo', row[MET.nagardo], { target: num(row[MET.nagardoTarget]), tl_low: null, cl_low: null, cl_high: null, tl_high: null });
  add(first, 'gluten', row[MET.gluten], maxOnly(row, MET.glutenTarget));
  // Taste: Go / No Go, the remark goes with it.
  const taste = text(row[MET.taste]).toLowerCase().replace(/[\s/-]/g, '');
  const tasteComment = text(row[MET.tasteComment]) || null;
  if (taste === 'go' || taste === 'nogo') first.push({ code: 'taste', value_bool: taste === 'go', comment: tasteComment, limits: null });
  return { first, mid, unreadTaste: taste && taste !== 'go' && taste !== 'nogo' ? text(row[MET.taste]) : null };
}

/**
 * The Metingen rows (arrays, header rows included) → samples to import.
 * ctx: { batchIdByNumber: Map('26123' → id), tankIdByCode: Map('HBT14' → id),
 *        parameterIdByCode: Map('alcohol' → id), currentYear }
 * Returns { samples: [{ import_ref, rowNumber, sample: {...lab_samples}, results: [{...lab_results}] }],
 *           skipped: [{ rowNumber, beer, batch, reason }], warnings: [{ rowNumber, text }] }
 */
function metingenToSamples(rows, ctx) {
  const samples = [], skipped = [], warnings = [];
  const seen = new Map();
  const currentYear = ctx.currentYear || new Date().getFullYear();
  (rows || []).forEach((row, i) => {
    if (i < MET_HEADER_ROWS || !row) return;
    const rowNumber = i + 1;
    const beer = text(row[MET.beer]);
    const batchText = text(row[MET.batch]);
    if (!beer && !batchText) return;   // empty row
    const skip = (reason) => skipped.push({ rowNumber, beer, batch: batchText, reason });
    const batchNumber = (/^(\d{5})/.exec(batchText) || [])[1];
    if (!batchNumber) return skip('No batch number');
    const batchId = ctx.batchIdByNumber.get(batchNumber);
    if (!batchId) return skip('Batch not in JERP');
    const place = metingenPlace(row[MET.location], row[MET.note], row[MET.hbt], row[MET.category]);
    if (!place) return skip(`Unknown location "${text(row[MET.location])}"`);
    const sampleDate = row[MET.sampleDate] instanceof Date ? row[MET.sampleDate] : null;
    if (!sampleDate) return skip('No sample date');
    let day = dayText(sampleDate);
    // A typo year (2029): the batch number gives the year.
    if (sampleDate.getUTCFullYear() > currentYear) {
      const fixed = `20${batchNumber.slice(0, 2)}${day.slice(4)}`;
      warnings.push({ rowNumber, text: `Sample date ${day} read as ${fixed}` });
      day = fixed;
    }
    const time = timeText(row[MET.time]);
    const measureDate = row[MET.measureDate] instanceof Date ? dayText(row[MET.measureDate]) : null;
    const measuredAt = measureDate && Number(measureDate.slice(0, 4)) <= currentYear ? localIso(measureDate, null) : localIso(day, time);
    // Excel writes "LT 27" for GLT27 and "GLT 55" for LT55.
    const otherCode = (c) => (/^GLT/.test(c) ? c.slice(1) : /^LT/.test(c) ? 'G' + c : null);
    const tankId = place.tank ? (ctx.tankIdByCode.get(place.tank) || ctx.tankIdByCode.get(otherCode(place.tank)) || null) : null;
    if (place.tank && !tankId) warnings.push({ rowNumber, text: `Tank ${place.tank} not in JERP` });
    const noteParts = [text(row[MET.location]), text(row[MET.note])].filter(Boolean);
    if (place.tank && !tankId) noteParts.push(place.tank);
    const { first, mid, unreadTaste } = metingenValues(row);
    if (unreadTaste) warnings.push({ rowNumber, text: `Taste "${unreadTaste}" is not Go / No Go: not imported` });
    if (!first.length && !mid.length) return skip('No values');

    let key = ['metingen', batchNumber, text(row[MET.location]), text(row[MET.note]), day, time || ''].join('|');
    const n = (seen.get(key) || 0) + 1;
    seen.set(key, n);
    if (n > 1) key += `#${n}`;

    const toResults = (list) => list.map(v => {
      const parameterId = ctx.parameterIdByCode.get(v.code);
      if (!parameterId) return null;
      const l = v.limits || {};
      return {
        parameter_id: parameterId,
        value_number: v.value_number ?? null,
        value_bool: v.value_bool ?? null,
        target: l.target ?? null, tl_low: l.tl_low ?? null, cl_low: l.cl_low ?? null, cl_high: l.cl_high ?? null, tl_high: l.tl_high ?? null,
        comment: v.comment || null,
        measured_at: v.value_number != null || v.value_bool != null ? measuredAt : null,
      };
    }).filter(Boolean);
    const sample = (suffix, note) => ({
      sample_type: 'beer', batch_id: batchId, stage: place.stage, tank_id: tankId, package_type: place.package_type,
      location_note: [...noteParts, note].filter(Boolean).join(' · ') || null,
      sampled_at: localIso(day, time), source: 'import', import_ref: key + suffix,
    });
    if (first.length) samples.push({ import_ref: key, rowNumber, sample: sample('', null), results: toResults(first) });
    if (mid.length) samples.push({ import_ref: key + '|mid', rowNumber, sample: sample('|mid', 'mid reading'), results: toResults(mid) });
  });
  return { samples, skipped, warnings };
}

// Columns of the Metingen sheet of the micro workbook (Control Chart Micro),
// 0-based (row 2 holds the headers). Values are cfu/100 ml as Excel has them.
const MIC = {
  beer: 0, batch: 2, location: 3, note: 4, hbt: 5, time: 6, sampleDate: 8, platedDate: 10, readDate: 11,
  nbbA: 12, nbbANote: 13, nbbASed: 14, nbbASedNote: 15, rr: 16, rrNote: 17, rrSed: 18, rrSedNote: 19,
  wln: 20, wlnNote: 21, wlnSed: 22, wlnSedNote: 23, pcr: 24, wld: 25, wldNote: 26,
  bacteriaCategory: 27, bacteriaConclusion: 28,
  nbbAYeast: 29, nbbAYeastNote: 30, nbbAYeastSed: 31, nbbAYeastSedNote: 32, wlnYeast: 33, wlnYeastNote: 34,
  wlnYeastSed: 35, wlnYeastSedNote: 36, yeastCategory: 38, yeastConclusion: 39, mould: 40,
  // plate counts behind the cfu columns, the plated volume and filter part
  nbbACount: 45, rrCount: 46, wlnCount: 47, wldCount: 48, nbbAYeastCount: 49, wlnYeastCount: 50,
  volume: 51, filterPart: 52,
  category: 57,
};

/** True when the rows are the micro workbook's Metingen sheet ("NBBA" in the header row). */
function isMicroSheet(rows) {
  const head = (rows && rows[1]) || [];
  return text(head[MIC.nbbA]) === 'NBBA' && text(head[MIC.wln]) === 'WLN';
}

/** Where a micro row was sampled: the keg filler and the filling categories on top of metingenPlace(). */
function microPlace(location, note, hbtNumber, category) {
  const loc = text(location);
  const hbtTank = isNum(num(hbtNumber)) ? `HBT${Number(num(hbtNumber))}` : null;
  if (/^vat/i.test(loc)) return { stage: 'end_product', tank: hbtTank, package_type: 'keg' };
  const placed = metingenPlace(location, note, hbtNumber, category);
  if (placed) return placed;
  const byFilling = { 'blik afvul': 'can', 'fles afvul': 'bottle', 'fust afvul': 'keg' };
  const cat = text(category).toLowerCase();
  return byFilling[cat] ? { stage: 'end_product', tank: hbtTank, package_type: byFilling[cat] } : null;
}

/**
 * The values of a micro row: { code, value_number, comment } per agar and
 * organism. No limits: the database judges them against the spec bible.
 * The sediment plates (sed) and conclusions go into the comments.
 */
function microValues(row) {
  const out = [];
  const join = (...parts) => parts.map(text).filter(Boolean).join(' · ') || null;
  const sed = (value, note) => (isNum(num(value)) ? join(`Sediment ${num(value)}`, note) : text(note) ? join('Sediment', note) : null);
  const add = (code, value, ...comments) => {
    if (isNum(num(value))) out.push({ code, value_number: num(value), comment: join(...comments) });
  };
  const conclusion = (category, textCol) => {
    const cat = text(category);
    return join(cat && !/^clean$/i.test(cat) ? `Conclusion: ${cat}` : '', textCol);
  };
  // The cfu cells are formulas: count / volume × 100 × filter part, at most 100.
  // ExcelJS drops a formula result of 0, so a cfu cell without a value but
  // with a plate count is worked out again the same way. cfu is a whole
  // number, rounded as JERP rounds a count (lab-micro.js cfuPer100ml).
  const cfu = (col, countCol) => {
    const v = num(row[col]);
    if (v !== null) return Math.round(v);
    const count = num(row[countCol]), volume = num(row[MIC.volume]), part = num(row[MIC.filterPart]);
    if (count === null || !volume || part === null) return null;
    return Math.min(100, Math.round((count / volume) * 100 * part));
  };
  const mould = num(row[MIC.mould]);
  add('nbb_a_bacteria', cfu(MIC.nbbA, MIC.nbbACount), row[MIC.nbbANote], sed(row[MIC.nbbASed], row[MIC.nbbASedNote]),
    conclusion(row[MIC.bacteriaCategory], row[MIC.bacteriaConclusion]), text(row[MIC.pcr]) ? `PCR: ${text(row[MIC.pcr])}` : '');
  add('rr_bacteria', cfu(MIC.rr, MIC.rrCount), row[MIC.rrNote], sed(row[MIC.rrSed], row[MIC.rrSedNote]));
  add('wln_bacteria', cfu(MIC.wln, MIC.wlnCount), row[MIC.wlnNote], sed(row[MIC.wlnSed], row[MIC.wlnSedNote]), mould > 0 ? `Mould ${mould}` : '');
  add('wld_bacteria', cfu(MIC.wld, MIC.wldCount), row[MIC.wldNote]);
  add('nbb_a_yeast', cfu(MIC.nbbAYeast, MIC.nbbAYeastCount), row[MIC.nbbAYeastNote], sed(row[MIC.nbbAYeastSed], row[MIC.nbbAYeastSedNote]),
    conclusion(row[MIC.yeastCategory], row[MIC.yeastConclusion]));
  add('wln_yeast', cfu(MIC.wlnYeast, MIC.wlnYeastCount), row[MIC.wlnYeastNote], sed(row[MIC.wlnYeastSed], row[MIC.wlnYeastSedNote]));
  return out;
}

/**
 * The micro Metingen rows (arrays, header rows included) → samples to
 * import, in the same shape as metingenToSamples(). sampled_at = sample date
 * and time; measured_at = the result date (Uitslag datum) at 12:00, else
 * the plating date, else the sample date.
 */
function microToSamples(rows, ctx) {
  const samples = [], skipped = [], warnings = [];
  const seen = new Map();
  const currentYear = ctx.currentYear || new Date().getFullYear();
  const dateOf = (v) => (v instanceof Date && v.getUTCFullYear() >= 2000 && v.getUTCFullYear() <= currentYear ? dayText(v) : null);
  (rows || []).forEach((row, i) => {
    if (i < MET_HEADER_ROWS || !row) return;
    const rowNumber = i + 1;
    const beer = text(row[MIC.beer]);
    const batchText = text(row[MIC.batch]);
    if (!beer && !batchText) return;
    const skip = (reason) => skipped.push({ rowNumber, beer, batch: batchText, reason });
    const batchNumber = (/^(\d{5})/.exec(batchText) || [])[1];
    if (!batchNumber) return skip('No batch number');
    const batchId = ctx.batchIdByNumber.get(batchNumber);
    if (!batchId) return skip('Batch not in JERP');
    const place = microPlace(row[MIC.location], row[MIC.note], row[MIC.hbt], row[MIC.category]);
    if (!place) return skip(`Unknown location "${text(row[MIC.location])}"`);
    const day = dateOf(row[MIC.sampleDate]) || dateOf(row[MIC.platedDate]);
    if (!day) return skip('No sample date');
    if (!dateOf(row[MIC.sampleDate])) warnings.push({ rowNumber, text: `No sample date: the plating date ${day} is used` });
    const time = timeText(row[MIC.time]);
    const readDay = dateOf(row[MIC.readDate]) || dateOf(row[MIC.platedDate]) || day;
    const measuredAt = localIso(readDay, null);
    const otherCode = (c) => (/^GLT/.test(c) ? c.slice(1) : /^LT/.test(c) ? 'G' + c : null);
    const tankId = place.tank ? (ctx.tankIdByCode.get(place.tank) || ctx.tankIdByCode.get(otherCode(place.tank)) || null) : null;
    if (place.tank && !tankId) warnings.push({ rowNumber, text: `Tank ${place.tank} not in JERP` });
    const noteParts = [text(row[MIC.location]), text(row[MIC.note])].filter((v, k, a) => v && a.indexOf(v) === k);
    if (place.tank && !tankId) noteParts.push(place.tank);
    const values = microValues(row);
    if (!values.length) return skip('No values');

    let key = ['micro', batchNumber, text(row[MIC.location]), text(row[MIC.note]), day, time || ''].join('|');
    const n = (seen.get(key) || 0) + 1;
    seen.set(key, n);
    if (n > 1) key += `#${n}`;
    samples.push({
      import_ref: key, rowNumber,
      sample: {
        sample_type: 'beer', batch_id: batchId, stage: place.stage, tank_id: tankId, package_type: place.package_type,
        location_note: noteParts.join(' · ') || null, sampled_at: localIso(day, time), source: 'import', import_ref: key,
      },
      results: values.map(v => {
        const parameterId = ctx.parameterIdByCode.get(v.code);
        return parameterId ? {
          parameter_id: parameterId, value_number: v.value_number, value_bool: null,
          target: null, tl_low: null, cl_low: null, cl_high: null, tl_high: null,
          comment: v.comment, measured_at: measuredAt,
        } : null;
      }).filter(Boolean),
    });
  });
  return { samples, skipped, warnings };
}

/** Skipped rows counted per reason, most first: [[reason, count]]. */
function countReasons(skipped) {
  const c = new Map();
  for (const s of skipped || []) {
    const r = s.reason.startsWith('Unknown location') ? 'Unknown location' : s.reason;
    c.set(r, (c.get(r) || 0) + 1);
  }
  return [...c.entries()].sort((a, b) => b[1] - a[1]);
}

return { MET, MIC, metingenToSamples, metingenPlace, metingenLimits, isMicroSheet, microPlace, microValues, microToSamples, timeText, localIso, countReasons };
})();

if (typeof module !== 'undefined' && module.exports) module.exports = LabImport;
