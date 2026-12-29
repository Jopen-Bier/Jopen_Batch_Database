// ============================================================================
// addition-lots.js — lots for yeast and cellar additions (Jaap, 15-12-2026).
//
// On a batch picked from stock (batches.lots_from_stock) the lot is chosen at
// the moment the addition is done, and the tick is not saved without it:
//   - yeast: "Pitched on" on Brewing (set_yeast_pitched_with_lots);
//   - fermentation / lagering: the action tag on the Fermentation log that
//     ticks off a plan step linked to the addition (tag_log_entry_with_lots);
//   - processing: the tick per HBT on Processing (tick_addition_with_lots).
// The amount is prefilled with the calculated amount and can be changed; the
// book-outs (source 'addition') go to accounting for sign-off, except yeast
// (booked in Mdrank with the other raw materials, see needsSignOff). Removing the
// tick returns the lots (the untick / untag functions).
//
// Pure helpers (tested in tests/addition-lots.test.js) and, in the browser,
// loadAdditionLots() and openAdditionLotsDialog().
//
// Browser: <script src="addition-lots.js"> after stock-units.js,
// batch-ingredients.js, order-picking.js and jopen-utils.js.
// Node: require('../addition-lots.js').
// ============================================================================

const ADDITION_LOT_TYPES = ['cellar_addition', 'yeast'];
const ADD_EPS = 1e-6;

const additionLotChoices = typeof lotChoices === 'function' ? lotChoices : require('./order-picking.js').lotChoices;

/**
 * Whether a batch line asks for its lot when it is added: a yeast or cellar
 * addition, also without an amount ("as needed", e.g. Lactic Acid: the amount
 * is typed in the popup). An amount of 0 = not used.
 */
function needsAdditionLot(row) {
  return !!row && ADDITION_LOT_TYPES.includes(row.addition_type) && !row.is_removed
    && (row.quantity === null || row.quantity === undefined || Number(row.quantity) !== 0);
}

/**
 * Whether "Cellar adds completed" waits for this line's lots: only lines with
 * an amount (an "as needed" addition is not always used).
 */
function requiresAdditionLot(row) {
  return needsAdditionLot(row) && row.quantity !== null && row.quantity !== undefined;
}

/**
 * Batches made before stock (lots_from_stock false, Jaap 28-12): on an
 * active batch an empty lot of a cellar addition, yeast or dry hop is chosen
 * from stock too, because those are still added from now on. A typed lot
 * number stays as it is. Malt, boil hops and brewing additions of those
 * batches were used before the stock count and keep the typed field.
 * active = the batch is not completed and its stage is not closed.
 */
const LATE_STOCK_TYPES = ['cellar_addition', 'yeast', 'dry_hop'];
function lateStockLine(batch, active, row) {
  return !!batch && !batch.lots_from_stock && !!active && !!row && !row.is_removed
    && LATE_STOCK_TYPES.includes(row.addition_type) && !String(row.lot_number || '').trim();
}

/** Active = not completed and not closed (as on Active batches). ctx = loadBatchContext result. */
function batchIsActive(ctx) {
  return !!ctx && !!ctx.batch && ctx.batch.status !== 'completed' && ctx.stage !== 'closed';
}

/** Whether the tick / tag of this line asks for its lot from stock. */
function asksStockLot(ctx, row) {
  if (!ctx || !ctx.batch || !needsAdditionLot(row)) return false;
  return ctx.batch.lots_from_stock ? true : lateStockLine(ctx.batch, batchIsActive(ctx), row);
}

/**
 * Lots booked for a line by hand (Overview "book a lot"): source 'addition'
 * without a tick or tag. A tick after that asks no lot again (26389, 28-12:
 * Super F booked on the Overview and again by its tag).
 */
function bookedByHand(movements, lineId) {
  return netBooked(movements, lineId, (m) => m.log_entry_tag_id == null && m.dosing_check_id == null) > ADD_EPS;
}

/** Net amount booked for a line (book-outs minus returns, source 'addition'); which = optional filter. */
function netBooked(movements, lineId, which) {
  return (movements || []).filter((m) => m.source === 'addition' && m.batch_ingredient_id === lineId && (!which || which(m)))
    .reduce((t, m) => t + (Number(m.quantity) || 0), 0);
}

const roundQ = (q) => Math.round(q * 1000) / 1000;

/**
 * First proposal for a line: the oldest lots, each up to what it has left,
 * until the amount is covered. need = { q, unit } or null; choices = lots in
 * offer order (lotChoices). Returns rows [{ lotId, quantity }] (quantity in
 * the lot unit, null when it cannot be calculated); one empty row when there
 * is no amount; [] when there is no lot.
 */
function proposeLots(need, choices, convert) {
  if (!choices.length) return [];
  if (!need || !(need.q > 0)) return [{ lotId: choices[0].lot_id, quantity: null }];
  const rows = [];
  let missing = need.q;   // in need.unit
  for (const lot of choices) {
    if (missing <= ADD_EPS) break;
    const inLot = convert(missing, need.unit, lot.unit);
    if (inLot === null) { if (!rows.length) rows.push({ lotId: lot.lot_id, quantity: null }); break; }
    const left = Math.max(0, Number(lot.remaining) || 0);
    const q = roundQ(Math.min(inLot, left));
    if (q <= 0) continue;
    rows.push({ lotId: lot.lot_id, quantity: q });
    missing -= convert(q, lot.unit, need.unit);
  }
  if (!rows.length) rows.push({ lotId: choices[0].lot_id, quantity: null });
  // Not enough stock: the last row takes the rest, so the shortage shows when saving.
  if (missing > ADD_EPS && rows[rows.length - 1].quantity !== null) {
    const last = rows[rows.length - 1];
    const lot = choices.find((c) => c.lot_id === last.lotId);
    const extra = convert(missing, need.unit, lot.unit);
    if (extra !== null) last.quantity = roundQ(last.quantity + extra);
  }
  return rows;
}

/**
 * What is wrong with the chosen lots, or null. lines = [{ id, name }],
 * rowsByLine = { [lineId]: [{ lotId, quantity }] }, lotsById = Map of
 * lot_balances rows. Every line needs a lot with an amount above 0, a lot
 * once per line, and no lot more than it has left (over all lines).
 */
function lotRowsError(lines, rowsByLine, lotsById) {
  const used = new Map();
  for (const line of lines) {
    const rows = (rowsByLine[line.id] || []).filter((r) => r.lotId);
    if (!rows.length) return `Choose the lot used for ${line.name}.`;
    if (rows.some((r) => !(Number(r.quantity) > 0))) return `Enter an amount above 0 for every lot of ${line.name}.`;
    if (new Set(rows.map((r) => r.lotId)).size !== rows.length) return `Choose each lot once for ${line.name}.`;
    rows.forEach((r) => used.set(r.lotId, (used.get(r.lotId) || 0) + Number(r.quantity)));
  }
  for (const [lotId, q] of used) {
    const lot = lotsById.get(lotId);
    if (!lot) return 'A chosen lot no longer exists.';
    if (q > Number(lot.remaining) + 0.0005) return `Lot ${lot.lot_code || '(no code)'} has only ${roundQ(Number(lot.remaining))} ${lot.unit || ''} left.`;
  }
  return null;
}

/** The rows as the database functions take them: [{ batch_ingredient_id, lot_id, quantity }]. */
function toLotBookings(rowsByLine) {
  return Object.entries(rowsByLine).flatMap(([lineId, rows]) => rows.filter((r) => r.lotId && Number(r.quantity) > 0)
    .map((r) => ({ batch_ingredient_id: Number(lineId), lot_id: Number(r.lotId), quantity: Number(r.quantity) })));
}

/**
 * Booked per lot on a line, or on one tick / tag: [{ lotId, quantity }]
 * (addition movements, lots with nothing left dropped). link = { dosingCheckId }
 * or { logEntryTagId } or omitted for the whole line.
 */
function additionLotsOf(movements, lineId, link = {}) {
  const per = new Map();
  (movements || []).filter((m) => m.source === 'addition' && (lineId == null || m.batch_ingredient_id === lineId)
    && (link.dosingCheckId == null || m.dosing_check_id === link.dosingCheckId)
    && (link.logEntryTagId == null || m.log_entry_tag_id === link.logEntryTagId))
    .forEach((m) => per.set(m.lot_id, (per.get(m.lot_id) || 0) + Number(m.quantity || 0)));
  return [...per].map(([lotId, quantity]) => ({ lotId, quantity: Math.round(quantity * 1e6) / 1e6 }))
    .filter((p) => Math.abs(p.quantity) > ADD_EPS);
}

// ---------------------------------------------------------------- browser
/**
 * Lot balances for the ingredient groups of these ingredient ids:
 * { groupOf: { ingredientId: groupId }, lots: lot_balances rows, error }.
 */
async function loadAdditionLots(ingredientIds) {
  const ids = [...new Set(ingredientIds.filter(Boolean))];
  if (!ids.length) return { groupOf: {}, lots: [], error: null };
  const ing = await supabaseClient.from('ingredients').select('id, ingredient_group_id').in('id', ids);
  if (ing.error) return { groupOf: {}, lots: [], error: ing.error };
  const groupOf = {};
  (ing.data || []).forEach((i) => { groupOf[i.id] = i.ingredient_group_id; });
  const groups = [...new Set(Object.values(groupOf).filter(Boolean))];
  const res = groups.length ? await supabaseClient.from('lot_balances').select('*').in('ingredient_group_id', groups).order('lot_id')
    : { data: [], error: null };
  return { groupOf, lots: res.data || [], error: res.error || null };
}

/**
 * The lot popup. opts = { title, intro, okLabel, lines: [{ id, name, need,
 * ingredientId, sub }], save(bookings) → Promise<error message | null> }.
 * Loads the lots, proposes the oldest ones for the amount, lets the user
 * change lots and amounts, and calls save with the bookings. Resolves true
 * when saved, false when cancelled, null when a lot popup is already open
 * (the second call is ignored).
 */
async function openAdditionLotsDialog(opts) {
  if (document.getElementById('al-dialog') || openAdditionLotsDialog.busy) return null;
  openAdditionLotsDialog.busy = true;
  try { return await showAdditionLotsDialog(opts); } finally { openAdditionLotsDialog.busy = false; }
}

async function showAdditionLotsDialog(opts) {
  const fmtQ = (q) => (q === null || q === undefined ? '' : String(roundQ(Number(q))));
  const loaded = await loadAdditionLots(opts.lines.map((l) => l.ingredientId));
  const lotsById = new Map(loaded.lots.map((l) => [l.lot_id, l]));
  const choicesFor = (line) => additionLotChoices(loaded.lots.filter((b) => b.ingredient_group_id === loaded.groupOf[line.ingredientId]));
  const rowsByLine = {};
  opts.lines.forEach((line) => { rowsByLine[line.id] = proposeLots(line.need, choicesFor(line), convertStockQuantity); });

  return new Promise((resolve) => {
    const overlay = document.createElement('div');
    overlay.className = 'br-dialog-overlay';
    overlay.id = 'al-dialog';
    let message = loaded.error ? `Could not load the stock: ${loaded.error.message || loaded.error}` : '';
    let busy = false;

    const lotLabel = (b) => `${b.lot_code || '(no code)'} · ${roundQ(Number(b.remaining))} ${b.unit || ''} left${b.best_before_date ? ' · BB ' + b.best_before_date.split('-').reverse().join('-') : ''}`;
    const render = () => {
      const lines = opts.lines.map((line) => {
        const choices = choicesFor(line);
        const rows = rowsByLine[line.id];
        const rowHtml = rows.map((r, i) => {
          const lot = lotsById.get(r.lotId);
          return `<tr>
            <td><select class="br-in" data-al-lot="${line.id}:${i}" aria-label="Lot for ${escapeHtml(line.name)}">
              <option value="">Choose lot…</option>${choices.map((b) => `<option value="${b.lot_id}"${b.lot_id === r.lotId ? ' selected' : ''}>${escapeHtml(lotLabel(b))}</option>`).join('')}</select></td>
            <td style="width:110px;"><input class="br-in" inputmode="decimal" data-al-q="${line.id}:${i}" value="${escapeHtml(fmtQ(r.quantity))}" aria-label="Amount from this lot"></td>
            <td style="width:30px;">${escapeHtml(lot ? lot.unit || '' : '')}</td>
            <td style="width:34px;">${rows.length > 1 ? `<button class="br-del" type="button" data-al-del="${line.id}:${i}" aria-label="Remove this lot">×</button>` : ''}</td></tr>`;
        }).join('');
        return `<div class="pk-line" data-al-line="${line.id}">
          <div class="pk-head"><b>${escapeHtml(line.name)}</b>${line.sub ? `<span class="br-note">${escapeHtml(line.sub)}</span>` : ''}
            <span class="pk-need">${line.need && line.need.q > 0 ? `Calculated <b>${escapeHtml(formatAmount(line.need))}</b>` : 'No amount in the recipe · <b>type what you added</b>'}</span></div>
          ${choices.length ? `<table class="pk-lots"><tbody>${rowHtml}</tbody></table>
            <div class="pk-add-row"><button class="br-ghost" type="button" data-al-add="${line.id}">+ Lot</button></div>`
            : '<div class="pk-msg err">No lot of this ingredient in stock. Book it in first (Inventory › Stock overview › Book in material).</div>'}</div>`;
      }).join('');
      overlay.innerHTML = `<div class="br-dialog pk-dialog single" role="dialog" aria-modal="true" aria-labelledby="al-title">
        <div class="br-dialog-title" id="al-title">${escapeHtml(opts.title)}</div>
        <div class="br-note">${escapeHtml(opts.intro || 'Which lot did you use? The amount is the calculated one; change it to what was really added. It is booked out and goes to accounting for sign-off.')}</div>
        <div style="display:flex; flex-direction:column; gap:8px;">${lines}</div>
        ${message ? `<div class="pk-msg err" role="alert">${escapeHtml(message)}</div>` : ''}
        <div class="br-dialog-buttons"><button type="button" class="br-ghost" data-al-btn="cancel">Cancel</button>
          ${opts.allowSkip ? `<button type="button" class="br-ghost" data-al-btn="skip"${busy ? ' disabled' : ''} title="The material was not booked into stock: save without a lot">No lot from stock</button>` : ''}
          <button type="button" class="br-primary" data-al-btn="ok"${busy ? ' disabled' : ''}>${escapeHtml(opts.okLabel || 'Book out lots')}</button></div></div>`;
    };
    const at = (key) => { const [lineId, i] = key.split(':').map(Number); return { rows: rowsByLine[lineId], i, lineId }; };
    const close = (value) => { overlay.remove(); document.removeEventListener('keydown', onKey); resolve(value); };
    const onKey = (e) => { if (e.key === 'Escape' && !busy) close(false); };

    overlay.addEventListener('change', (e) => {
      const el = e.target;
      if (el.dataset.alLot) { const { rows, i } = at(el.dataset.alLot); rows[i].lotId = el.value ? Number(el.value) : null; render(); }
      if (el.dataset.alQ) { const { rows, i } = at(el.dataset.alQ); const t = el.value.trim().replace(',', '.'); rows[i].quantity = t === '' ? null : Number(t); }
    });
    overlay.addEventListener('click', async (e) => {
      if (e.target === overlay) { if (!busy) close(false); return; }
      const add = e.target.closest('[data-al-add]');
      if (add) {
        const lineId = Number(add.dataset.alAdd);
        const line = opts.lines.find((l) => l.id === lineId);
        const taken = rowsByLine[lineId].map((r) => r.lotId);
        const next = choicesFor(line).find((b) => !taken.includes(b.lot_id));
        rowsByLine[lineId].push({ lotId: next ? next.lot_id : null, quantity: null });
        return render();
      }
      const del = e.target.closest('[data-al-del]');
      if (del) { const { rows, i } = at(del.dataset.alDel); rows.splice(i, 1); return render(); }
      const btn = e.target.closest('[data-al-btn]');
      if (!btn) return;
      if (btn.dataset.alBtn === 'cancel') return close(false);
      if (btn.dataset.alBtn === 'skip') {
        // batches made before stock: save the tick without a lot (opts.save with no lots)
        busy = true; render();
        const skipError = await opts.save([]);
        busy = false;
        if (skipError) { message = skipError; return render(); }
        return close(true);
      }
      // read amounts typed but not yet "changed"
      overlay.querySelectorAll('[data-al-q]').forEach((el) => { const { rows, i } = at(el.dataset.alQ); const t = el.value.trim().replace(',', '.'); rows[i].quantity = t === '' ? null : Number(t); });
      message = lotRowsError(opts.lines, rowsByLine, lotsById) || '';
      if (message) return render();
      busy = true; render();
      const error = await opts.save(toLotBookings(rowsByLine));
      busy = false;
      if (error) { message = error; return render(); }
      close(true);
    });
    document.addEventListener('keydown', onKey);
    render();
    document.body.appendChild(overlay);
    const first = overlay.querySelector('[data-al-q]');
    if (first) first.focus();
  });
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { bookedByHand, netBooked, ADDITION_LOT_TYPES, LATE_STOCK_TYPES, lateStockLine, batchIsActive, asksStockLot, needsAdditionLot, requiresAdditionLot, proposeLots, lotRowsError, toLotBookings, additionLotsOf };
}
