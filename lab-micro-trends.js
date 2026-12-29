// Micro trends (lab-charts.html, tab "Micro trends"): the failure rate of the
// micro samples per week or month and per place, as the Dashboard sheet of
// the micro workbook. Browser and Node (tests/lab-micro-trends.test.js).
//
// The workbook scores every sample twice:
//   beer spoilers  NBB-A (+ RR) bacteria, a failure above 0
//   hygiene        WLN bacteria (+ WLD), a failure above 25
// and shows the average of those 1/0 scores per week, per location category.
// Here a sample fails a score when one of its values of that score is out of
// spec by the spec bible (the same limits); a sample without a judged value
// of the score is left out. The places are the workbook's location categories.
const LabMicroTrends = (() => {
  const SCORES = {
    spoilers: { label: 'Beer spoilers', codes: ['nbb_a_bacteria', 'rr_bacteria'], text: 'NBB-A and RR bacteria' },
    hygiene: { label: 'Hygiene', codes: ['wln_bacteria', 'wld_bacteria'], text: 'WLN and WLD bacteria' },
  };
  const PLACES = [
    { key: 'can', label: 'Can line' },
    { key: 'bottle', label: 'Bottle line' },
    { key: 'keg', label: 'Keg line' },
    { key: 'hbt', label: 'HBT' },
    { key: 'cellar', label: 'Cellar' },
    { key: 'processing', label: 'Processing' },
  ];
  const JUDGED = ['in_spec', 'warning', 'out_of_spec'];

  /** The place of a sample: can / bottle / keg (filling), hbt, cellar, processing or other. */
  function placeOf(s) {
    if (s.stage === 'end_product') return ['can', 'bottle', 'keg'].includes(s.package_type) ? s.package_type : 'other';
    return ['hbt', 'cellar', 'processing'].includes(s.stage) ? s.stage : 'other';
  }

  /** 1 when a value of the score is out of spec, 0 when they are all judged within, null when none is judged. */
  function sampleFailure(results, score) {
    const codes = SCORES[score].codes;
    const judged = (results || []).filter(r => codes.includes(r.code) && JUDGED.includes(r.verdict));
    if (!judged.length) return null;
    return judged.some(r => r.verdict === 'out_of_spec') ? 1 : 0;
  }

  const pct = (failed, n) => (n ? Math.round((1000 * failed) / n) / 10 : null);

  /**
   * Failure rate per period, oldest first: [{ key, label, n, failed, rate, rolling }].
   * periodOf(sampled_at) → { key, label, order } (an ISO week or a month);
   * rate is % with one decimal; rolling pools the last `window` periods that
   * have samples (the period itself included), so one quiet week does not
   * break the line.
   */
  function periodRates(samples, periodOf, score, window = 4) {
    const byKey = new Map();
    for (const s of samples || []) {
      const f = sampleFailure(s.results, score);
      if (f === null) continue;
      const p = periodOf(s.sampled_at);
      if (!byKey.has(p.key)) byKey.set(p.key, { key: p.key, label: p.label, order: p.order, n: 0, failed: 0 });
      const row = byKey.get(p.key);
      row.n += 1;
      row.failed += f;
    }
    const rows = [...byKey.values()].sort((a, b) => a.order - b.order);
    rows.forEach((row, i) => {
      row.rate = pct(row.failed, row.n);
      const last = rows.slice(Math.max(0, i - window + 1), i + 1);
      row.rolling = pct(last.reduce((a, r) => a + r.failed, 0), last.reduce((a, r) => a + r.n, 0));
    });
    return rows;
  }

  /**
   * The recent trend of one place: the failure rate of the last `weeks` weeks
   * against the `weeks` before, by sample date. { now, before } each
   * { n, failed, rate }; rising when now is above before.
   */
  function recentTrend(samples, score, today, weeks = 4) {
    const day = 86400000;
    const end = new Date(today).getTime() + day;   // today included
    const span = weeks * 7 * day;
    const sum = (from, to) => {
      let n = 0, failed = 0;
      for (const s of samples || []) {
        const t = new Date(s.sampled_at).getTime();
        if (t < from || t >= to) continue;
        const f = sampleFailure(s.results, score);
        if (f === null) continue;
        n += 1; failed += f;
      }
      return { n, failed, rate: pct(failed, n) };
    };
    const now = sum(end - span, end), before = sum(end - 2 * span, end - span);
    return { now, before, rising: now.rate !== null && before.rate !== null && now.rate > before.rate };
  }

  return { SCORES, PLACES, placeOf, sampleFailure, periodRates, recentTrend };
})();

if (typeof module !== 'undefined' && module.exports) module.exports = LabMicroTrends;
