// ============================================================================
// processing.js — calculations of the Processing tab: session duration, HBT
// end value, CO2 / O2 / turbidity / PU status, minimum maturation and the
// cellar loss. Rules: docs/batch-report/business-rules.md ("Processing /
// HBT"); test: tests/processing.test.js.
//
// Browser: <script src="processing.js">. Node: require('../processing.js').
// Package formats (PACKAGE_FORMATS, formatsText) live in batch-stages.js.
// ============================================================================

const O2_HBT_MAX_PPB = 50;            // O2 in HBT: red from 50 ppb (business-rules.md)

function procNumber(value) {
  if (value === null || value === undefined || value === '') return null;
  const n = Number(String(value).replace(',', '.'));
  return Number.isFinite(n) ? n : null;
}

function minutesOfDay(time) {
  const m = /^(\d{1,2}):(\d{2})/.exec(String(time || ''));
  return m ? Number(m[1]) * 60 + Number(m[2]) : null;
}

/** Minutes from start to end time; an end before the start runs past midnight. */
function durationMinutes(start, end) {
  const a = minutesOfDay(start), b = minutesOfDay(end);
  if (a === null || b === null) return null;
  return b >= a ? b - a : b + 1440 - a;
}

/** 140 -> '2h 20m'. */
function durationText(minutes) {
  if (minutes === null || minutes === undefined) return '—';
  return `${Math.floor(minutes / 60)}h ${String(minutes % 60).padStart(2, '0')}m`;
}

/**
 * End value of an HBT = its last reading (by sort_order) that has a level; a
 * row that is still being filled in does not count yet.
 */
function hbtEnd(readings) {
  const sorted = readings.filter((r) => procNumber(r.level_hl) !== null)
    .sort((a, b) => a.sort_order - b.sort_order || a.id - b.id);
  return sorted[sorted.length - 1] || null;
}

/**
 * CO2 spec of a target from recipe_specs (Recipe › Specifications): bottle,
 * can or keg, with its tolerance ('-' or text = 0). { spec, tol } or null.
 */
function co2Spec(specs, target) {
  const p = specs || {};
  const field = target === 'keg' || target === 'tank' ? 'co2_keg' : target === 'bottle' ? 'co2_bottle' : target === 'can' ? 'co2_can' : null;   // tank beer has the keg spec
  const spec = field ? procNumber(p[field]) : null;
  if (spec === null) return null;
  return { spec, tol: procNumber(p[field + '_tol']) || 0 };
}

/** 'OK' | 'High' | 'Low' | null (no value or no spec). */
function co2Status(value, spec) {
  const v = procNumber(value);
  if (v === null || !spec) return null;
  if (Math.abs(v - spec.spec) <= spec.tol + 1e-9) return 'OK';
  return v > spec.spec ? 'High' : 'Low';
}

const o2High = (value) => procNumber(value) !== null && procNumber(value) >= O2_HBT_MAX_PPB;
/** Turbidity above the recipe's turbidity after separation. */
const turbidityHigh = (value, max) => procNumber(value) !== null && procNumber(max) !== null && procNumber(value) > procNumber(max);
/** PU outside pasteurisation ± tol. */
function puOutOfSpec(value, spec, tol) {
  const v = procNumber(value), s = procNumber(spec);
  if (v === null || s === null) return false;
  return Math.abs(v - s) > (procNumber(tol) || 0) + 1e-9;
}

/**
 * Minimum maturation: days since lagering started vs the recipe lagering
 * time. { days, required, ok } — ok null when either is unknown.
 */
function maturation(lageringStartedAt, lageringTimeDays, now = new Date()) {
  const required = procNumber(lageringTimeDays);
  const days = lageringStartedAt ? (new Date(now) - new Date(lageringStartedAt)) / 86400000 : null;
  return { days, required, ok: days === null || required === null ? null : days >= required };
}

/**
 * Cellar loss = volume into GLT + beer in from splits − splits from GLT / LT
 * − total HBT end volume. transfers: batch_transfers rows going out;
 * hbtTankIds: tank ids of the batch's HBTs (a transfer from one of those is
 * after processing, not a cellar split); incomingHl: batch_stages.incoming_volume_hl.
 */
function cellarLoss({ gltVolumeHl, transfers = [], hbtTankIds = [], hbtEndTotalHl, incomingHl = 0 }) {
  const hbt = new Set(hbtTankIds);
  const splitsHl = transfers.filter((t) => !hbt.has(t.from_tank_id)).reduce((s, t) => s + (procNumber(t.volume_hl) || 0), 0);
  const incoming = procNumber(incomingHl) || 0;
  const glt = procNumber(gltVolumeHl) === null && incoming ? 0 : procNumber(gltVolumeHl);
  if (glt === null) return { lossHl: null, splitsHl, negative: false };
  const lossHl = glt + incoming - splitsHl - (procNumber(hbtEndTotalHl) || 0);
  return { lossHl, splitsHl, negative: lossHl < -1e-9 };
}

/**
 * Transport tank (Jaap, 11-12-2026): a tanks row with transport_article_id set.
 * Beer is processed straight into it (not through an HBT); the database makes
 * its filling session and filling report line from the end value on Processing.
 */
function isTransportTank(tank) {
  return !!tank && tank.transport_article_id !== null && tank.transport_article_id !== undefined;
}

/**
 * "Intended for" choices of a normal HBT: tank beer goes into a transport tank,
 * so 'tank' is only offered when an older fill already has it.
 * formats = PACKAGE_FORMATS, current = the HBT's intended_formats.
 */
function hbtFormatChoices(formats, current) {
  const have = new Set(current || []);
  return formats.filter((f) => f.code !== 'tank' || have.has('tank'));
}

/**
 * Day an HBT was filled ('YYYY-MM-DD'): the first processing date of the
 * sessions its readings belong to, else the day the HBT row was made.
 */
function hbtFilledOn(hbt, readings, sessions) {
  const ids = new Set(readings.filter((r) => r.batch_hbt_id === hbt.id).map((r) => r.processing_session_id).filter(Boolean));
  const dates = sessions.filter((s) => ids.has(s.id) && s.processing_date).map((s) => String(s.processing_date).slice(0, 10)).sort();
  return dates[0] || (hbt.created_at ? String(hbt.created_at).slice(0, 10) : null);
}

/**
 * E-mail of the Processing tab (wishlist #30): the content of the Excel
 * sheet "Verwerking" that used to be copied into the mail, in the app's look. Input is already
 * resolved to display values (null = empty):
 * { batchNumber, beerName, risk,
 *   specs: { turbidity, pu, puTol, o2Max, co2Bottle, co2BottleTol, co2Can, co2CanTol, co2Keg, co2KegTol },
 *   lagering: { startDate, days },
 *   sessions: [{ number, date, start, end, duration, operatorStart, operatorEnd, tank,
 *     outlet, discharges, interval, centrifugeIn: { time, o2, co2, o2Bad }, centrifugeOut,
 *     startFlow, startTurbidity, startTurbidityBad }],
 *   comments: [{ time, text, by }], tasting: { result, comment },
 *   hbts: [{ name, formats, readings: [{ hl, o2, co2, target, flow, turbidity, comment,
 *     o2Bad, co2Bad, turbidityBad }], end: { hl, o2, co2, o2Bad, co2Bad },
 *     avgO2, avgPu, avgTurbidity, avgFlow, avgO2Bad, avgPuBad, avgTurbidityBad }],
 *   totalEndHl, cellarLossHl, cellarLossNegative, gltEmpty }.
 * The *Bad flags are the page's out-of-spec checks (red cells); the e-mail
 * shows the same values in red.
 * Returns { subject, text, html }: text for the mailto body, html (in the
 * look of the batch report pages) to paste into the message.
 */
function processingSummary(d) {
  const v = (x, unit) => (x === null || x === undefined || x === '' ? '—' : `${x}${unit ? ' ' + unit : ''}`);
  const esc = (x) => String(x ?? '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  const yn = (x) => (x === true ? 'Yes' : x === false ? 'No' : '—');
  const tol = (x) => (x === null || x === undefined || x === '' ? '' : `±${x}`);
  const subject = `Processing ${d.batchNumber} ${d.beerName || ''}`.trim();
  const sp = d.specs || {}, lg = d.lagering || {}, tasting = d.tasting || {};
  const result = tasting.result === 'go' ? 'Go' : tasting.result === 'no_go' ? 'Not go' : '—';
  const sessions = d.sessions || [], hbts = d.hbts || [], comments = d.comments || [];

  // ---- plain text (mailto body)
  const t = [subject, `Beer: ${v(d.beerName)} · Batch: ${v(d.batchNumber)} · Risk: ${v(d.risk)}`, '',
    'SPECIFICATIONS',
    `  Turbidity after centrifuge ≤ ${v(sp.turbidity, 'EBC')} · Pasteurisation ${v(sp.pu, 'PU')} ${tol(sp.puTol)} · O2 in HBT < ${v(sp.o2Max, 'ppb')}`,
    `  CO2 bottle ${v(sp.co2Bottle, 'g/l')} ${tol(sp.co2BottleTol)} · CO2 can ${v(sp.co2Can, 'g/l')} ${tol(sp.co2CanTol)} · CO2 keg ${v(sp.co2Keg, 'g/l')} ${tol(sp.co2KegTol)}`, '',
    'LAGERING', `  Start ${v(lg.startDate)} · ${v(lg.days, 'days')}`];
  sessions.forEach((s) => {
    t.push('', `PROCESSING · SESSION ${s.number}`,
      `  ${v(s.date)} · ${v(s.start)}–${v(s.end)} (${v(s.duration)}) · operator start ${v(s.operatorStart)}, end ${v(s.operatorEnd)}`,
      `  From ${v(s.tank)} (${v(s.outlet)}) · discharges ${v(s.discharges)} every ${v(s.interval, 'min')}`,
      `  Centrifuge in ${v(s.centrifugeIn.time)}: O2 ${v(s.centrifugeIn.o2, 'ppb')}, CO2 ${v(s.centrifugeIn.co2, 'g/l')}`,
      `  Centrifuge out ${v(s.centrifugeOut.time)}: O2 ${v(s.centrifugeOut.o2, 'ppb')}, CO2 ${v(s.centrifugeOut.co2, 'g/l')} · flow ${v(s.startFlow, 'hl/h')} · turbidity ${v(s.startTurbidity, 'EBC')}`);
  });
  if (comments.length) { t.push('', 'COMMENTS PROCESSING'); comments.forEach((c) => t.push(`  ${c.time ? c.time + ' ' : ''}${c.text}${c.by ? ' (' + c.by + ')' : ''}`)); }
  t.push('', `TASTING: ${result}${tasting.comment ? ' · ' + tasting.comment : ''}`);
  if (hbts.length) t.push('', 'BRIGHT BEER TANKS (HBT)');
  hbts.forEach((h) => (h.readings || []).forEach((r) => t.push(`  ${h.name}: ${v(r.hl, 'hl')} · ${v(r.o2, 'ppb')} · ${v(r.co2, 'g/l')} · ${v(r.target)}${r.flow != null || r.turbidity != null ? ` · ${v(r.flow, 'hl/h')} · ${v(r.turbidity, 'EBC')}` : ''}${r.comment ? ' · ' + r.comment : ''}`)));
  if (hbts.length) {
    t.push('', 'TOTAL MEASURED VOLUMES');
    hbts.forEach((h) => t.push(`  End value ${h.name}: ${v(h.end.hl, 'hl')} · O2 ${v(h.end.o2, 'ppb')} · CO2 ${v(h.end.co2, 'g/l')}`));
  }
  t.push(`  Total end volume ${v(d.totalEndHl, 'hl')} · cellar loss ${v(d.cellarLossHl, 'hl')} · GLT empty? ${yn(d.gltEmpty)}`);

  // ---- html: the look of the batch report pages (batch-report.css colours).
  // Outlook renders mail with Word: only tables, fixed widths, bgcolor and
  // td styles survive, so the cards are tables, not styled divs.
  const C = { ink: '#1c2b26', paper: '#f6f4ee', line: '#e2ddd0', muted: '#6b6355', hop: '#33473a', alert: '#a3492f',
    hopTint: '#e1ead9', zebra: '#faf9f5', alertTint: '#f8dcd3', alertText: '#8f2909' };
  const W = 700;                                    // card width in px
  const FONT = `font-family:Arial,Helvetica,sans-serif;font-size:13px;color:${C.ink};`;
  const cell = (x, style = '') => `<td style="${FONT}${style}">${x}</td>`;
  const table = (width, rows, extra = '') => `<table role="presentation" width="${width}" cellpadding="0" cellspacing="0" border="0" style="width:${width}px;border-collapse:collapse;${extra}">${rows}</table>`;
  const card = (title, inner) => table(W, `<tr><td bgcolor="${C.hop}" style="${FONT}background:${C.hop};color:#ffffff;font-size:12px;font-weight:bold;letter-spacing:1px;text-transform:uppercase;padding:8px 14px;">${esc(title)}</td></tr>
      <tr><td bgcolor="#ffffff" style="${FONT}background:#ffffff;border:1px solid ${C.line};border-top:0;padding:12px 14px;">${inner}</td></tr>`)
    + table(W, `<tr><td height="12" style="font-size:1px;line-height:12px;">&nbsp;</td></tr>`);
  const badStyle = `background:${C.alertTint};color:${C.alertText};font-weight:bold;`;
  const kv = (pairs, width) => table(width, pairs.map(([k, x, bad]) => `<tr>${cell(esc(k), `color:${C.muted};padding:3px 12px 3px 0;width:${Math.round(width * 0.55)}px;`)}${bad
    ? `<td bgcolor="${C.alertTint}" style="${FONT}${badStyle}padding:3px 6px;">${esc(v(x))}</td>` : cell(esc(v(x)), 'font-weight:bold;padding:3px 0;')}</tr>`).join(''));
  const twoCols = (left, right) => table(W - 30, `<tr><td valign="top" width="${(W - 30) / 2}" style="width:${(W - 30) / 2}px;">${left}</td><td valign="top" width="${(W - 30) / 2}" style="width:${(W - 30) / 2}px;">${right}</td></tr>`);
  const grid = (head, rows) => table(W - 30, `<tr>${head.map(([h, r]) => `<td bgcolor="${C.hopTint}" style="${FONT}background:${C.hopTint};font-size:11px;font-weight:bold;color:${C.hop};text-align:${r ? 'right' : 'left'};padding:5px 8px;border-bottom:2px solid ${C.hop};">${esc(h)}</td>`).join('')}</tr>
${rows.map((cells, i) => `<tr>${cells.map((c) => c(i % 2 ? C.zebra : '#ffffff')).join('')}</tr>`).join('\n')}`, 'margin-top:6px;');
  // A grid cell: value, right-aligned?, out of spec? Rows alternate white / zebra.
  const td = (x, r, bad) => (bg) => `<td bgcolor="${bad ? C.alertTint : bg}" style="${FONT}background:${bad ? C.alertTint : bg};${bad ? badStyle : ''}text-align:${r ? 'right' : 'left'};padding:4px 8px;border-bottom:1px solid ${C.line};">${esc(v(x))}</td>`;
  const half = (W - 30) / 2;
  const co2 = (spec, t) => (spec === null || spec === undefined || spec === '' ? null : `${spec} g/l ${tol(t)}`.trim());
  const goColor = tasting.result === 'go' ? C.hop : tasting.result === 'no_go' ? C.alert : C.muted;
  const pill = tasting.result ? `<span style="background:${goColor};color:#ffffff;font-weight:bold;padding:2px 10px;border-radius:10px;">&nbsp;${esc(result)}&nbsp;</span>`
    : `<b style="color:${C.muted};">${esc(result)}</b>`;
  const body = [
    table(W, `<tr>${cell(`<span style="font-size:20px;font-weight:bold;">Processing · ${esc(d.batchNumber)} · ${esc(d.beerName || '')}</span><br>
      <span style="color:${C.muted};">Beer risk category: <b style="color:${C.ink};">${esc(v(d.risk))}</b></span>`, 'padding:0 0 12px;')}</tr>`),
    card('Specifications', twoCols(
      kv([['Turbidity after centrifuge', sp.turbidity == null ? null : `≤ ${sp.turbidity} EBC`], ['Pasteurisation', sp.pu == null ? null : `${sp.pu} PU ${tol(sp.puTol)}`.trim()], ['O2 in HBT', `< ${sp.o2Max} ppb`]], half),
      kv([['CO2 bottle', co2(sp.co2Bottle, sp.co2BottleTol)], ['CO2 can', co2(sp.co2Can, sp.co2CanTol)], ['CO2 keg', co2(sp.co2Keg, sp.co2KegTol)]], half))),
    card('Lagering', kv([['Start date lagering', lg.startDate], ['Days on lagering', lg.days]], half)),
    ...sessions.map((s) => card(`Processing session ${s.number}`, twoCols(
      kv([['Date', s.date], ['Start – end', `${v(s.start)} – ${v(s.end)}`], ['Duration', s.duration], ['Operators', `${v(s.operatorStart)} / ${v(s.operatorEnd)}`]], half),
      kv([['Processed from (G)LT', s.tank], ['Outlet', s.outlet], ['Discharges', s.discharges == null ? null : `${s.discharges} · every ${v(s.interval, 'min')}`]], half))
      + grid([['Measurement'], ['Time'], ['O2 (ppb)', 1], ['CO2 (g/l)', 1], ['Flow (hl/h)', 1], ['Turbidity (EBC)', 1]], [
        [td('Centrifuge in'), td(s.centrifugeIn.time), td(s.centrifugeIn.o2, 1, s.centrifugeIn.o2Bad), td(s.centrifugeIn.co2, 1), td(null, 1), td(null, 1)],
        [td('Centrifuge out'), td(s.centrifugeOut.time), td(s.centrifugeOut.o2, 1, s.centrifugeOut.o2Bad), td(s.centrifugeOut.co2, 1), td(s.startFlow, 1), td(s.startTurbidity, 1, s.startTurbidityBad)]]))),
    card('Comments & tasting', (comments.length ? grid([['Time'], ['Comment'], ['By']], comments.map((c) => [td(c.time), td(c.text), td(c.by)]))
      : `<p style="margin:0;${FONT}color:${C.muted};">No processing comments.</p>`)
      + `<p style="margin:10px 0 0;${FONT}">Tasting: ${pill}${tasting.comment ? ` · ${esc(tasting.comment)}` : ''}</p>`),
    card('Bright beer tanks (HBT)', hbts.length ? hbts.map((h, i) => table(W - 30, `<tr><td bgcolor="${C.hopTint}" style="${FONT}background:${C.hopTint};color:${C.hop};font-weight:bold;padding:5px 8px;">${esc(h.name)}${h.formats ? ` <span style="font-weight:normal;">· ${esc(h.formats)}</span>` : ''}</td></tr>`, `margin-top:${i ? 14 : 0}px;`)
      + grid([['HL', 1], ['O2 (ppb)', 1], ['CO2 (g/l)', 1], ['Target'], ['Flow (hl/h)', 1], ['Turbidity (EBC)', 1], ['Comments']],
        (h.readings || []).map((r) => [td(r.hl, 1), td(r.o2, 1, r.o2Bad), td(r.co2, 1, r.co2Bad), td(r.target), td(r.flow, 1), td(r.turbidity, 1, r.turbidityBad), td(r.comment)]))).join('')
      : `<p style="margin:0;${FONT}color:${C.muted};">No HBT readings yet.</p>`),
    card('Total measured volumes', (hbts.length ? grid([['HBT'], ['HL', 1], ['O2 (ppb)', 1], ['CO2 (g/l)', 1], ['Avg. in-line O2', 1], ['Avg. PU', 1], ['Avg. turbidity', 1], ['Avg. flow', 1]],
        hbts.map((h) => [td(h.name), td(h.end.hl, 1), td(h.end.o2, 1, h.end.o2Bad), td(h.end.co2, 1, h.end.co2Bad), td(h.avgO2, 1, h.avgO2Bad), td(h.avgPu, 1, h.avgPuBad), td(h.avgTurbidity, 1, h.avgTurbidityBad), td(h.avgFlow, 1)])) : '')
      + `<p style="margin:10px 0 0;font-size:1px;">&nbsp;</p>`
      + kv([['Total end volume', d.totalEndHl == null ? null : `${d.totalEndHl} hl`], ['Cellar loss', d.cellarLossHl == null ? null : `${d.cellarLossHl} hl`, d.cellarLossNegative], ['GLT empty?', yn(d.gltEmpty)]], half)
      + (d.cellarLossNegative ? `<p style="margin:6px 0 0;${FONT}color:${C.alertText};">More out than in — check splits and HBT volumes.</p>` : '')),
  ].join('\n');
  const html = table(W + 28, `<tr><td bgcolor="${C.paper}" style="background:${C.paper};padding:14px;">${body}</td></tr>`);
  return { subject, text: t.join('\n'), html };
}

// --- HBT calculators (Jaap, 15-12) ------------------------------------------
// Nagardo and PGA / alginate are dosed per HBT. The ratio is the batch line on
// the Overview (Nagardo mg/l = ppm, alginate l/hl) and is not changed here.
// PGA goes in while filling, so its volume is the operator's estimate from the
// planning. Nagardo is dosed once the HBT is full: its volume is the HBT's end
// value, checked by two people (orange) and weighed out with the lab (green).

/** Ratio of the first batch line whose ingredient name matches: { ratio, unit } or null. */
function hbtCalcRatio(ingredients, names, kind) {
  const re = kind === 'nagardo' ? /nagardo/i : /pga|alginat/i;
  const line = (ingredients || []).find((r) => r.addition_type === 'cellar_addition' && !r.is_removed && re.test(names[r.ingredient_id] || r.note || ''));
  if (!line) return null;
  return { ratio: procNumber(line.quantity), unit: line.unit || '' };
}

/** Nagardo for an HBT from its end value: { volumeL, weightG, waterL } or null. Weight = l × ppm / 1000, 1 % solution. */
function hbtNagardo(endHl, ppm) {
  const hl = procNumber(endHl), p = procNumber(ppm);
  if (!(hl > 0) || !(p > 0)) return null;
  const volumeL = Math.round(hl * 100 * 10) / 10;
  const weightG = volumeL * p / 1000;
  return { volumeL, weightG, waterL: weightG / 10 };
}

/** PGA / alginate for an estimated volume (hl): { preL, alginateG, waterL } or null. Pre-solution l = l/hl × hl. */
function hbtAlginate(volumeHl, rateLPerHl) {
  const hl = procNumber(volumeHl), r = procNumber(rateLPerHl);
  if (!(hl > 0) || !(r > 0)) return null;
  const preL = r * hl;
  return { preL, alginateG: preL * 0.02 * 1000, waterL: preL };
}

/**
 * Nagardo status of an HBT: 'open' (not checked), 'checked' (two signatures,
 * saved: orange) or 'weighed' (lab signed the weighing: green).
 */
function nagardoStatus(hbt) {
  const h = hbt || {};
  if (h.nagardo_weighed_at) return 'weighed';
  if (h.nagardo_checked_at) return 'checked';
  return 'open';
}

/** PGA / alginate status of an HBT: 'open' or 'done' (marked done: green; no sign-off). */
function alginateStatus(hbt) {
  return hbt && hbt.alginate_done_at ? 'done' : 'open';
}

/**
 * true when the checked calculation no longer matches the HBT: its end value
 * or the ratio changed after the two signatures (the check has to be redone).
 */
function nagardoCheckStale(hbt, endHl, ppm) {
  if (nagardoStatus(hbt) === 'open') return false;
  const now = hbtNagardo(endHl, ppm);
  return !now || Math.abs(now.volumeL - procNumber(hbt.nagardo_volume_l)) > 0.05 || procNumber(hbt.nagardo_ppm) !== procNumber(ppm);
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = {
    hbtCalcRatio, hbtNagardo, hbtAlginate, nagardoStatus, nagardoCheckStale, alginateStatus,
    processingSummary,
    O2_HBT_MAX_PPB, durationMinutes, durationText, hbtEnd, hbtFilledOn, isTransportTank, hbtFormatChoices,
    co2Spec, co2Status, o2High, turbidityHigh, puOutOfSpec, maturation, cellarLoss,
  };
}
