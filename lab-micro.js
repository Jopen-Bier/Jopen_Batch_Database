// Lab micro rounds (lab-micro.html): plate numbers, cfu, the queue and the
// state of a round. Browser and Node (tests/lab-micro.test.js).
//
// A plating day has up to 4 rounds of up to 5 samples. Each round also gets
// a flow cabinet plate (position 0) and a negative control (position 6). The
// day sheet numbers the plates (round - 1) × 6 + position: round 2 is plates
// 7–12, its flow cabinet plate "FC 2". Same rule as lab_micro_plates.
const LabMicro = (() => {
  const MAX_ROUNDS = 4;
  const MAX_SAMPLES = 5;
  const DEFAULT_VOLUME_ML = 50;
  const READ_AFTER_DAYS = 5;
  const AGAR_LABELS = { nbb_a: 'NBB-A', wln: 'WLN', rr: 'RR', macconkey: 'MacConkey', nbb_b: 'NBB-B', wld: 'WLD' };
  const ORGANISM_LABELS = { bacteria: 'Bacteria', yeast: 'Yeast' };

  /** The agars of a list of micro parameters, in the order of their first parameter: [{ agar, label, params }]. */
  function microAgars(params) {
    const byAgar = new Map();
    for (const p of [...(params || [])].sort((a, b) => a.sort_order - b.sort_order)) {
      if (p.category !== 'micro' || !p.agar) continue;
      if (!byAgar.has(p.agar)) byAgar.set(p.agar, { agar: p.agar, label: AGAR_LABELS[p.agar] || p.agar, params: [] });
      byAgar.get(p.agar).params.push(p);
    }
    return [...byAgar.values()];
  }

  /** The plate number on the day sheet: '8', or 'FC 2' for the flow cabinet plate. */
  function plateNumber(roundNo, position) {
    return position === 0 ? `FC ${roundNo}` : String((roundNo - 1) * 6 + position);
  }

  /** Short reference of a plate, as on the results list: 'R2-8', 'R2-FC'. */
  function plateCode(roundNo, position) {
    return `R${roundNo}-${position === 0 ? 'FC' : (roundNo - 1) * 6 + position}`;
  }

  /** cfu/100 ml from a colony count, as the database trigger: capped at 100; no volume (flow cabinet) = the count. */
  function microCfu(count, volumeMl) {
    if (count === null || count === undefined || count === '' || !Number.isFinite(Number(count))) return null;
    const c = Number(count);
    if (volumeMl === null || volumeMl === undefined) return c;
    return Math.min(100, Math.round(c * 100 / Number(volumeMl)));
  }

  const dayOf = (iso) => String(iso || '').slice(0, 10);

  /** Whole days between a sample's day and today (yyyy-mm-dd), never below 0. */
  function waitingDays(sampledAt, todayIso) {
    const ms = Date.parse(dayOf(todayIso) + 'T00:00:00Z') - Date.parse(dayOf(sampledAt) + 'T00:00:00Z');
    return Number.isFinite(ms) ? Math.max(0, Math.round(ms / 86400000)) : null;
  }

  /** yyyy-mm-dd plus n days. */
  function addDays(dayIso, n) {
    const d = new Date(dayOf(dayIso) + 'T12:00:00Z');
    d.setUTCDate(d.getUTCDate() + n);
    return d.toISOString().slice(0, 10);
  }

  const MONTHS = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  // A timestamp as its local day; a plain yyyy-mm-dd stays as it is.
  const localDay = (v) => /^\d{4}-\d{2}-\d{2}$/.test(String(v)) ? String(v)
    : (d => `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`)(new Date(v));
  /** '23 Dec' for a day or timestamp. */
  function shortDay(v) {
    if (!v) return '';
    const [, m, d] = localDay(v).split('-');
    return `${Number(d)} ${MONTHS[Number(m) - 1]}`;
  }
  /** '23-12-2026', as on the paper day sheet. */
  function sheetDate(v) {
    if (!v) return '';
    const [y, m, d] = localDay(v).split('-');
    return `${d}-${m}-${y}`;
  }

  /**
   * Samples waiting to be plated: they have micro results and no plate yet.
   * samples: [{ id, sampled_at, micro: [results], plate }]. Oldest first.
   */
  // Imported samples (Excel history) were read in Excel: never in the queue.
  function microQueue(samples) {
    return (samples || []).filter(s => !s.plate && !s.imported && (s.micro || []).length)
      .sort((a, b) => String(a.sampled_at).localeCompare(String(b.sampled_at)) || a.id - b.id);
  }

  /** The lowest free round number of a day (rounds: that day's rounds), or null when all 4 are used. */
  function nextRoundNo(roundsOfDay) {
    const used = new Set((roundsOfDay || []).map(r => r.round_no));
    for (let n = 1; n <= MAX_ROUNDS; n++) if (!used.has(n)) return n;
    return null;
  }

  /** Why a round cannot start yet, or null. selection: [{ sample_id, volume_ml, parameter_ids }]. */
  function roundProblem(selection, roundsOfDay) {
    if (!selection || !selection.length) return 'Tick the samples for this round.';
    if (selection.length > MAX_SAMPLES) return `A round holds at most ${MAX_SAMPLES} samples.`;
    if (nextRoundNo(roundsOfDay) === null) return `This day has ${MAX_ROUNDS} rounds already.`;
    if (selection.some(s => !(s.parameter_ids || []).length)) return 'Each sample needs at least one agar.';
    if (selection.some(s => !(Number(s.volume_ml) > 0))) return 'Each sample needs a volume in ml.';
    return null;
  }

  /** A result has its reading: a count, a value, or presence answered. */
  const hasReading = (r) => r.colony_count !== null && r.colony_count !== undefined
    || r.value_number !== null && r.value_number !== undefined
    || r.value_bool !== null && r.value_bool !== undefined;

  /**
   * State of a round: 'complete' (every plate read), 'to_read' (read day
   * reached), or 'incubating'. results: the micro results of its plates.
   */
  function roundState(round, results, todayIso) {
    if ((results || []).length && results.every(hasReading)) return 'complete';
    return dayOf(todayIso) >= dayOf(round.read_on) ? 'to_read' : 'incubating';
  }

  /**
   * Rows of the day sheet: per round, the flow cabinet, five sample places
   * (empty ones too, as on paper) and the negative control.
   * rounds: [{ id, round_no }], plates: [{ round_id, position, ... }].
   */
  function daySheetRows(rounds, plates) {
    const rows = [];
    for (const r of [...(rounds || [])].sort((a, b) => a.round_no - b.round_no)) {
      for (let pos = 0; pos <= 6; pos++) {
        const plate = (plates || []).find(p => p.round_id === r.id && p.position === pos) || null;
        rows.push({ round_no: r.round_no, position: pos, number: plateNumber(r.round_no, pos), plate });
      }
    }
    return rows;
  }

  return {
    MAX_ROUNDS, MAX_SAMPLES, DEFAULT_VOLUME_ML, READ_AFTER_DAYS, AGAR_LABELS, ORGANISM_LABELS,
    microAgars, plateNumber, plateCode, microCfu, waitingDays, addDays, shortDay, sheetDate, localDay, microQueue,
    nextRoundNo, roundProblem, hasReading, roundState, daySheetRows,
  };
})();

if (typeof module !== 'undefined' && module.exports) module.exports = LabMicro;
