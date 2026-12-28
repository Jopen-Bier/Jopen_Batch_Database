// Lab release / block of an HBT (Lab module step 9), shared by the batch
// Quality tab, Processing, Filling and Active batches. Its own file because
// lab.js does not load on Processing (a global name clash with
// batch-brews.js). Browser and Node (tests/lab-release.test.js).

/**
 * Lab's release state of an HBT (step 9): the newest of its decisions
 * (lab_hbt_decisions rows) decides: 'released' or 'blocked'; 'withdrawn' or
 * none = 'waiting'. An HBT released on Processing before Lab took the button
 * over has released_at but no decision: 'released', legacy.
 * Returns { state, last (decision or null), legacy }.
 */
function hbtReleaseState(hbt, decisions) {
  const own = (decisions || []).filter(d => d.batch_hbt_id === hbt.id).sort((a, b) => a.id - b.id);
  const last = own.length ? own[own.length - 1] : null;
  if (!last) return { state: hbt.released_at ? 'released' : 'waiting', last: null, legacy: !!hbt.released_at };
  return { state: last.decision === 'withdrawn' ? 'waiting' : last.decision, last, legacy: false };
}

/** What Lab should look at before deciding on an HBT: its samples' values out of spec, physical and micro apart. */
function hbtLabIssues(hbtId, samples) {
  const own = (samples || []).filter(s => s.batch_hbt_id === hbtId);
  const results = own.flatMap(s => s.results || s.lab_results || []);
  const isMicro = (r) => (r.category || (r.param && r.param.category)) === 'micro';
  const out = (micro) => results.filter(r => r.verdict === 'out_of_spec' && isMicro(r) === micro).length;
  const pending = results.filter(r => r.verdict === 'no_value').length;
  return { samples: own.length, physicalOut: out(false), microOut: out(true), pending };
}

/** Short text of an HBT's state for Processing, Filling and the batch cards. */
function hbtReleaseLabel(rel, initialsOf = () => '') {
  if (rel.state === 'blocked') return `Blocked by Lab${rel.last.reason ? ': ' + rel.last.reason : ''}`;
  if (rel.state === 'released') return rel.legacy ? 'Released (on Processing)' : `Released by Lab${initialsOf(rel.last.decided_by) ? ' · ' + initialsOf(rel.last.decided_by) : ''}`;
  return 'Waiting for Lab';
}

if (typeof module !== 'undefined' && module.exports) module.exports = { hbtReleaseState, hbtLabIssues, hbtReleaseLabel };
