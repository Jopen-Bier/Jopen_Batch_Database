// ============================================================================
// filling-checks.js — the operator checks of a filling session, per package
// type, as on the filling forms (can, bottle, keg; Jaap, 30-12-2026). Used by
// the Filling tab and the Filling overview. Test: tests/filling-checks.test.js.
//
// A check has one or more signatures (`signs`: column in filling_sessions,
// moment, optional `na` column for "N.A.") and optionally an amount. `flag` =
// the older boolean of the check, kept in step with the signatures: sessions
// from before the initials existed only have that.
// ============================================================================

// Sessions from this day on use the checks below, older ones the earlier list.
const FILLING_CHECKS_FROM = '2026-12-30';

const FILLING_CHECKS = {
  can: [
    { title: 'Manual cleaning routine done', note: 'SOP Blikvuller start schoonmaak and SOP Blik eind schoonmaak',
      signs: [{ field: 'cleaning_start_by', na: 'is_cleaning_start_na', moment: 'Start of production' },
        { field: 'cleaning_end_by', na: 'is_cleaning_end_na', moment: 'End of production' }] },
    { title: 'Traceability / packaging check', note: 'See the checklist', flag: 'is_first_package_checked',
      signs: [{ field: 'first_package_checked_by', moment: 'Start production', who: '1st operator' },
        { field: 'first_package_checked_by_2', moment: '1st packaging', who: '2nd operator' }] },
    { title: 'Seamer check', signs: [{ field: 'seamer_checked_by', moment: '1st packaging' }] },
    { title: 'Ionized air blower check', signs: [{ field: 'air_blower_checked_by', moment: '1st packaging' }] },
    { title: 'Empty can pallets, 1st layer', note: 'Foreign materials, e.g. plastic, after the depal removed the cover',
      amount: { field: 'can_pallets_checked', label: 'Pallets checked' },
      signs: [{ field: 'can_pallets_checked_by', moment: 'Checked by' }] },
  ],
  bottle: [
    { title: 'Manual cleaning routine done', note: 'SOP Flessenvuller start schoonmaak and WP.170.04.02.01',
      signs: [{ field: 'cleaning_end_by', na: 'is_cleaning_end_na', moment: 'End of production' }] },
    { title: 'Traceability / filling check', note: 'See the checklist', flag: 'is_first_package_checked',
      signs: [{ field: 'first_package_checked_by', moment: '1st packaging', who: '1st operator' },
        { field: 'first_package_checked_by_2', moment: '1st packaging', who: '2nd operator' }] },
    { title: 'oPRP 4 · cork width measurement', signs: [{ field: 'cork_width_checked_by', moment: 'Start production' }] },
    { title: 'Filling pipe check', note: 'Operational check', flag: 'is_fill_tube_checked_first',
      signs: [{ field: 'fill_tube_checked_first_by', moment: 'Start production' }] },
    { title: 'CCP #2 · bursting bottle procedure', flag: 'are_burst_bottles_controlled',
      signs: [{ field: 'burst_bottles_controlled_by', moment: 'Start production' }] },
    { title: 'Visual check rinser', signs: [{ field: 'rinser_checked_by', moment: 'Start production' }] },
  ],
  keg: [
    { title: 'Pallet letter & stickers check', flag: 'is_first_package_checked',
      signs: [{ field: 'first_package_checked_by', moment: '1st operator' },
        { field: 'first_package_checked_by_2', moment: '2nd operator' }] },
    { title: 'Line clean', signs: [{ field: 'line_clean_checked_by', moment: 'Start production' }] },
  ],
};

// The checks until 29-12-2026; `format` = only for that package type.
const EARLIER_FILLING_CHECKS = [
  { title: 'First package check', flag: 'is_first_package_checked',
    signs: [{ field: 'first_package_checked_by', moment: '1st operator' }, { field: 'first_package_checked_by_2', moment: '2nd operator' }] },
  { title: 'Fill tube detection · first package', flag: 'is_fill_tube_checked_first',
    signs: [{ field: 'fill_tube_checked_first_by', moment: 'Operator' }] },
  { title: 'Fill tube detection · end of batch', flag: 'is_fill_tube_checked_end',
    signs: [{ field: 'fill_tube_checked_end_by', moment: 'Operator' }] },
  { title: 'Burst bottles under control', flag: 'are_burst_bottles_controlled', format: 'bottle',
    signs: [{ field: 'burst_bottles_controlled_by', moment: 'Operator' }] },
];

/** The checks of a session. No package chosen yet, or tank beer: none. */
function fillingChecks(session, format) {
  if (session.filling_date && session.filling_date < FILLING_CHECKS_FROM) {
    return EARLIER_FILLING_CHECKS.filter((c) => !c.format || c.format === format);
  }
  return FILLING_CHECKS[format] || [];
}

/** Earlier checks that were filled in but are not on the form of this session. */
function otherFilledChecks(session, format) {
  const shown = new Set(fillingChecks(session, format).map((c) => c.flag));
  return EARLIER_FILLING_CHECKS.filter((c) => !shown.has(c.flag) && (session[c.flag] || c.signs.some((s) => session[s.field])));
}

const isSigned = (session, sign) => !!session[sign.field] || !!(sign.na && session[sign.na]);
const isAmountFilled = (session, check) => !check.amount
  || (session[check.amount.field] !== null && session[check.amount.field] !== undefined);

function isCheckDone(session, check) {
  if (check.flag && session[check.flag]) return true;
  return check.signs.every((s) => isSigned(session, s)) && isAmountFilled(session, check);
}

/** Checks not done for a session (titles). Empty list = all done. */
function missingChecks(session, format) {
  return fillingChecks(session, format).filter((c) => !isCheckDone(session, c)).map((c) => c.title);
}

/** What to save when a signature is chosen: value = user id, 'na' or ''. */
function signPatch(session, check, field, value) {
  const sign = check.signs.find((s) => s.field === field);
  const patch = { [field]: value && value !== 'na' ? value : null };
  if (sign.na) patch[sign.na] = value === 'na';
  if (check.flag) patch[check.flag] = check.signs.every((s) => isSigned({ ...session, ...patch }, s));
  return patch;
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { FILLING_CHECKS_FROM, FILLING_CHECKS, EARLIER_FILLING_CHECKS, fillingChecks, otherFilledChecks, isSigned, isCheckDone, missingChecks, signPatch };
}
