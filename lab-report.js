// Lab reporting (lab-charts.html, batch-quality.html): FTR per sample and per
// week, control chart statistics and the off-spec list. Browser and Node
// (tests/lab-report.test.js).
//
// FTR as in the control charts workbook: per sample, the share of its judged
// values that are within TL (a warning between CL and TL still counts as
// right); per week, the average of those sample shares. Taste is left out,
// as in the workbook (checked on the 2026 sheet: HBT weeks match it). "HBT" is the HBT
// stage, "filling" the end product. Oxygen (HSO / DO / TPO) is judged like
// any other value, so the workbook's "oxygen always 0" error is gone.
const LabReport = (() => {
  const JUDGED = ['in_spec', 'warning', 'out_of_spec'];
  const OXYGEN = ['headspace_o2', 'dissolved_o2', 'tpo'];
  const round1 = (x) => Math.round(x * 10) / 10;

  const counts = (r) => JUDGED.includes(r.verdict) && r.code !== 'taste';

  /** Share 0–1 of a sample's judged values (taste left out) that are not out of spec; null when none is judged. */
  function sampleFtr(results) {
    const judged = (results || []).filter(counts);
    if (!judged.length) return null;
    return judged.filter(r => r.verdict !== 'out_of_spec').length / judged.length;
  }

  /** Results of a parameter set: 'all', 'no_oxygen' or 'oxygen' (r.code is the parameter code). */
  function pickResults(results, set) {
    if (set === 'oxygen') return (results || []).filter(r => OXYGEN.includes(r.code));
    if (set === 'no_oxygen') return (results || []).filter(r => !OXYGEN.includes(r.code));
    return results || [];
  }

  /** Average of sample FTRs in % (1 decimal) with the number of samples: { ftr, n }. */
  function averageFtr(samples, set) {
    const shares = (samples || []).map(s => sampleFtr(pickResults(s.results, set))).filter(x => x !== null);
    return { ftr: shares.length ? round1(100 * shares.reduce((a, b) => a + b, 0) / shares.length) : null, n: shares.length };
  }

  /**
   * FTR per ISO week. samples: [{ sampled_at, stage, results: [{ code, verdict }] }];
   * weekOf(sampled_at) → { year, week, key }. Returns rows oldest first:
   * { key, year, week, total, hbt, filling } with each { ftr, n }.
   */
  function weeklyFtr(samples, weekOf, set = 'all') {
    const byWeek = new Map();
    for (const s of samples || []) {
      const w = weekOf(s.sampled_at);
      if (!byWeek.has(w.key)) byWeek.set(w.key, { ...w, samples: [] });
      byWeek.get(w.key).samples.push(s);
    }
    return [...byWeek.values()].sort((a, b) => a.key.localeCompare(b.key)).map(w => ({
      key: w.key, year: w.year, week: w.week,
      total: averageFtr(w.samples, set),
      hbt: averageFtr(w.samples.filter(s => s.stage === 'hbt'), set),
      filling: averageFtr(w.samples.filter(s => s.stage === 'end_product'), set),
    })).filter(w => w.total.n);
  }

  /** Counts of results by verdict, plus judged (with a limit) and pending (no value yet). */
  function verdictCounts(results) {
    const c = { in_spec: 0, warning: 0, out_of_spec: 0, no_spec: 0, pending: 0, judged: 0 };
    for (const r of results || []) {
      if (r.verdict === 'no_value' || (r.value_number == null && r.value_bool == null && !JUDGED.includes(r.verdict))) c.pending++;
      else if (JUDGED.includes(r.verdict)) { c[r.verdict]++; c.judged++; }
      else c.no_spec++;
    }
    return c;
  }

  /** Samples with at least one value out of spec, and the values: [{ sample, results }]. */
  function offSpec(samples, set = 'all') {
    return (samples || []).map(s => ({ sample: s, results: pickResults(s.results, set).filter(r => r.verdict === 'out_of_spec' && r.code !== 'taste') }))
      .filter(x => x.results.length);
  }

  /**
   * Control chart figures for one parameter: points [{ value, verdict,
   * tl_low, tl_high }] in time order. Cpk against the TL of the newest
   * point (one-sided when it has one limit); null without a spread.
   */
  function controlStats(points) {
    const vals = (points || []).filter(p => Number.isFinite(p.value));
    const n = vals.length;
    if (!n) return { n: 0, inSpec: 0, warnings: 0, out: 0, inSpecPct: null, mean: null, sd: null, cpk: null };
    const out = vals.filter(p => p.verdict === 'out_of_spec').length;
    const warnings = vals.filter(p => p.verdict === 'warning').length;
    const mean = vals.reduce((a, p) => a + p.value, 0) / n;
    const sd = n > 1 ? Math.sqrt(vals.reduce((a, p) => a + (p.value - mean) ** 2, 0) / (n - 1)) : null;
    const last = vals[n - 1];
    const sides = [];
    if (Number.isFinite(last.tl_high)) sides.push((last.tl_high - mean) / 3);
    if (Number.isFinite(last.tl_low)) sides.push((mean - last.tl_low) / 3);
    const cpk = sd && sides.length ? Math.min(...sides) / sd : null;
    return { n, inSpec: n - out - warnings, warnings, out, inSpecPct: round1(100 * (n - out) / n), mean, sd, cpk };
  }

  /** A timestamp as its local day (yyyy-mm-dd); a plain day stays as it is. */
  function localDay(v) {
    if (/^\d{4}-\d{2}-\d{2}$/.test(String(v))) return String(v);
    const d = new Date(v);
    return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`;
  }

  /**
   * Label positions for line ends: y values (px) pushed apart so labels at
   * least `gap` px apart do not overlap, staying inside [top, bottom].
   */
  function spreadLabels(ys, gap, top, bottom) {
    const order = ys.map((y, i) => ({ y, i })).sort((a, b) => a.y - b.y);
    for (let k = 1; k < order.length; k++) order[k].y = Math.max(order[k].y, order[k - 1].y + gap);
    const over = order.length ? order[order.length - 1].y - bottom : 0;
    if (over > 0) order.forEach(o => { o.y -= over; });
    for (let k = order.length - 2; k >= 0; k--) order[k].y = Math.min(order[k].y, order[k + 1].y - gap);
    if (order.length && order[0].y < top) { const d = top - order[0].y; order.forEach(o => { o.y += d; }); }
    const out = []; order.forEach(o => { out[o.i] = o.y; });
    return out;
  }

  /** Nice round axis ticks between lo and hi (about `count` of them). */
  function niceTicks(lo, hi, count = 5) {
    if (!Number.isFinite(lo) || !Number.isFinite(hi)) return [];
    if (lo === hi) { lo -= 1; hi += 1; }
    const raw = (hi - lo) / count;
    const mag = 10 ** Math.floor(Math.log10(raw));
    const step = [1, 2, 2.5, 5, 10].map(m => m * mag).find(s => s >= raw);
    const ticks = [];
    for (let v = Math.ceil(lo / step) * step; v <= hi + step * 1e-9; v += step) ticks.push(Number(v.toFixed(10)));
    return ticks;
  }

  return { OXYGEN, sampleFtr, pickResults, averageFtr, weeklyFtr, offSpec, controlStats, niceTicks, localDay, spreadLabels, verdictCounts };
})();

if (typeof module !== 'undefined' && module.exports) module.exports = LabReport;
