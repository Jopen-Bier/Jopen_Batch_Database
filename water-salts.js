// ============================================================================
// water-salts.js — calculation core of the Water salts calculator (recipe page).
//
// Pure functions, no DOM and no Supabase: also testable in Node
// (see tests/water-salts.test.js). Source water and caps come from the table
// water_settings (Settings › Water); the salt factors are fixed below.
//
// Order (agreed with Jaap):
//   0. Sodium   -> Natrium Chloride (the only sodium source), but never so much
//                  that chloride passes the (capped) Cl target.
//   1. Chloride -> the rest from Calcium Chloride (flakes).
//   2. Sulfate  -> Calcium Sulfaat and/or Magnesium Sulfaat.
//   3. Calcium  -> Calcium Sulfaat up to the Ca target; the remaining sulfate
//                  from Magnesium Sulfaat. Above the Mg cap Calcium Sulfaat
//                  takes over; above the Ca cap Calcium Sulfaat stops (sulfate
//                  then stays below target). Caps always win over the order.
// Amounts per brew are rounded to 10 g (when split: ⅔ mash and ⅓ boil, each
// rounded on its own); the resulting profile uses what is actually weighed.
// Baking soda and other additions are deliberately left out.
//
// The salt `name`s are the names of the ingredients in the database: the
// recipe page finds the ingredient by this name when it adds the salts to the
// recipe. Change them only together with the ingredient names.
// ============================================================================

// ppm (mg/L) per 1 g/hl (= 10 mg/L) of each salt
const WATER_SALTS = [
  { key: 'cacl', name: 'Calcium Chloride', formula: 'CaCl₂·2H₂O (flakes)', adds: 'Cl + Ca', ions: { ca: 2.726, cl: 4.792 } },
  { key: 'gips', name: 'Calcium Sulfaat', formula: 'CaSO₄·2H₂O (gypsum)', adds: 'SO₄ + Ca', ions: { ca: 2.328, so4: 5.579 } },
  { key: 'epsom', name: 'Magnesium Sulfaat', formula: 'MgSO₄·7H₂O (Epsom)', adds: 'SO₄ + Mg', ions: { mg: 0.986, so4: 3.897 } },
  { key: 'nacl', name: 'Natrium Chloride', formula: 'NaCl', adds: 'Na + Cl', ions: { na: 3.934, cl: 6.066 } },
];
const WATER_IONS = ['ca', 'mg', 'na', 'cl', 'so4'];
const WATER_SPLIT_MASH = 2 / 3;

function waterNumber(v) {
  if (v === null || v === undefined || v === '') return null;
  const n = Number(v);
  return Number.isFinite(n) ? n : null;
}

/**
 * @param {object} p
 *   source: { ca, mg, na, cl, so4, alkalinity }   (ppm)
 *   caps:   { ca, mg, cl, so4 }                    (ppm)
 *   target: { ca, mg, na, cl, so4, ratio }         (ppm; empty = no target)
 *   hl:     brew size
 *   split:  true = ⅔ mash / ⅓ boil
 * @returns { salts, profile, result, messages, ratio, ratioTarget, hl, split }
 */
function calculateWaterSalts(p) {
  const B = {}; WATER_IONS.forEach((k) => { B[k] = waterNumber(p.source[k]) ?? 0; });
  const alk = waterNumber(p.source.alkalinity);
  const CAP = { ca: waterNumber(p.caps.ca) ?? Infinity, mg: waterNumber(p.caps.mg) ?? Infinity, cl: waterNumber(p.caps.cl) ?? Infinity, so4: waterNumber(p.caps.so4) ?? Infinity };
  const D = {}; ['ca', 'mg', 'na', 'cl', 'so4', 'ratio'].forEach((k) => { D[k] = waterNumber(p.target[k]); });
  const hl = waterNumber(p.hl) ?? 0;
  const F = {}; WATER_SALTS.forEach((z) => { F[z.key] = z.ions; });

  // Capped working target; an empty target = source water (nothing to add).
  const T = {
    ca: Math.min(D.ca ?? B.ca, CAP.ca),
    cl: Math.min(D.cl ?? B.cl, CAP.cl),
    so4: Math.min(D.so4 ?? B.so4, CAP.so4),
    na: D.na ?? B.na,
  };

  // 0. sodium -> NaCl, limited by the Cl target
  const naclForNa = Math.max(0, (T.na - B.na) / F.nacl.na);
  const naclMaxCl = Math.max(0, (T.cl - B.cl) / F.nacl.cl);
  const nacl = Math.min(naclForNa, naclMaxCl);
  const naLimited = naclForNa > naclMaxCl + 1e-9;
  // 1. remaining chloride -> CaCl2
  const cacl = Math.max(0, (T.cl - B.cl - nacl * F.nacl.cl) / F.cacl.cl);
  const caAfterCl = B.ca + cacl * F.cacl.ca;
  // 2./3. sulfate -> gypsum and/or epsom
  const dS = Math.max(0, T.so4 - B.so4);
  const dCa = T.ca - caAfterCl;
  let gips, epsom;
  if (dCa <= 0) { gips = 0; epsom = dS / F.epsom.so4; }
  else if (dCa >= dS * F.gips.ca / F.gips.so4) { gips = dS / F.gips.so4; epsom = 0; }
  else { gips = dCa / F.gips.ca; epsom = (dS - gips * F.gips.so4) / F.epsom.so4; }
  let mgCapped = false;
  if (B.mg + epsom * F.epsom.mg > CAP.mg) {
    epsom = Math.max(0, (CAP.mg - B.mg) / F.epsom.mg);
    gips = Math.max(0, (dS - epsom * F.epsom.so4) / F.gips.so4);
    mgCapped = true;
  }
  let caCapped = false;
  if (caAfterCl + gips * F.gips.ca > CAP.ca + 1e-9) {
    gips = Math.max(0, (CAP.ca - caAfterCl) / F.gips.ca);
    caCapped = true;
  }

  // Round to 10 g per brew (when split, each part on its own).
  const exact = { cacl, gips, epsom, nacl };
  const round10 = (g) => Math.round(g / 10) * 10;
  const salts = WATER_SALTS.map((z) => {
    const totalExact = hl > 0 ? exact[z.key] * hl : 0;
    const total = round10(totalExact);
    const mash = p.split ? round10(total * WATER_SPLIT_MASH) : total;
    const boil = p.split ? round10(total * (1 - WATER_SPLIT_MASH)) : 0;
    const weighed = mash + boil;
    return {
      key: z.key, name: z.name, formula: z.formula, adds: z.adds,
      perBrew: weighed, mash, boil,
      gphl: hl > 0 ? weighed / hl : 0,
      gphlMash: hl > 0 ? mash / hl : 0,
      gphlBoil: hl > 0 ? boil / hl : 0,
    };
  });

  // Resulting profile with the amounts actually weighed
  const R = Object.assign({}, B);
  salts.forEach((z) => {
    const ions = F[z.key];
    Object.keys(ions).forEach((ion) => { R[ion] += z.gphl * ions[ion]; });
  });
  const ratio = R.so4 > 0 ? R.cl / R.so4 : null;
  const ratioTarget = D.ratio !== null ? D.ratio : (D.cl !== null && D.so4 ? D.cl / D.so4 : null);

  const messages = [];
  const capName = { ca: 'Calcium', cl: 'Chloride', so4: 'Sulfate', mg: 'Magnesium' };
  ['ca', 'cl', 'so4', 'mg'].forEach((k) => {
    if (D[k] !== null && D[k] > CAP[k]) messages.push(`${capName[k]} target ${Math.round(D[k])} ppm is above the cap of ${CAP[k]} ppm (Settings › Water); calculated to ${CAP[k]}.`);
  });
  if (D.cl !== null && D.cl < B.cl) messages.push(`Chloride target is below the source water (${Math.round(B.cl)} ppm): salts cannot lower it.`);
  if (D.so4 !== null && D.so4 < B.so4) messages.push(`Sulfate target is below the source water (${Math.round(B.so4)} ppm): salts cannot lower it.`);
  if (D.na !== null && D.na < B.na - 1) messages.push(`Sodium target is below the source water (${Math.round(B.na)} ppm): salts cannot lower it.`);
  if (naLimited) messages.push('Sodium stays below target: more Natrium Chloride would push chloride over its target (chloride comes first).');
  if (dCa < 0) messages.push(`Calcium Chloride alone already brings calcium to ${Math.round(caAfterCl)} ppm, above the target. No Calcium Sulfaat; sulfate comes from Magnesium Sulfaat.`);
  if (mgCapped && !caCapped) messages.push(`Magnesium is capped at ${CAP.mg} ppm. The rest of the sulfate comes from Calcium Sulfaat, so calcium ends above target.`);
  if (caCapped && !mgCapped) messages.push(`Calcium is capped at ${CAP.ca} ppm: less Calcium Sulfaat, so sulfate ends below target.`);
  if (mgCapped && caCapped) messages.push(`Magnesium (${CAP.mg} ppm) and calcium (${CAP.ca} ppm) are both at their cap, so no more sulfate can be added.`);
  if (D.ca !== null && T.ca - R.ca > 3 && !(dCa < 0) && !caCapped) messages.push(`Calcium ends ${Math.round(T.ca - R.ca)} ppm below target: chloride and sulfate are already at target, so no more calcium salt can be added.`);

  // Status per ion (same tolerances as in the mockup)
  const TOL = { cl: 3, so4: 3, ca: 3, mg: 2, na: 3 };
  const PRIO = { cl: '1st', so4: '2nd', ca: '3rd', na: '4th', mg: '' };
  const LABEL = { cl: 'Chloride', so4: 'Sulfate', ca: 'Calcium', mg: 'Magnesium', na: 'Sodium' };
  const profile = ['cl', 'so4', 'ca', 'mg', 'na'].map((k) => {
    let status;
    if (D[k] === null) status = 'none';
    else if (CAP[k] !== undefined && D[k] > CAP[k] && Math.abs(R[k] - CAP[k]) <= TOL[k]) status = 'cap';
    else if (Math.abs(R[k] - D[k]) <= TOL[k]) status = 'ok';
    else status = R[k] > D[k] ? 'above' : 'below';
    return { key: k, label: LABEL[k], prio: PRIO[k], source: B[k], plus: R[k] - B[k], result: R[k], target: D[k], status, deviation: D[k] === null ? null : R[k] - D[k] };
  });
  profile.push({ key: 'alk', label: 'Alkalinity', prio: '', source: alk, plus: 0, result: alk, target: null, status: 'unchanged', deviation: null });
  let ratioStatus = 'none';
  if (ratio !== null && ratioTarget !== null) {
    const tol = Math.max(Math.abs(ratioTarget) * 0.1, 0.05);
    ratioStatus = Math.abs(ratio - ratioTarget) <= tol ? 'ok' : (ratio > ratioTarget ? 'above' : 'below');
  }
  profile.push({ key: 'ratio', label: 'Ratio Cl : SO₄', prio: 'control', source: B.so4 > 0 ? B.cl / B.so4 : null, plus: null, result: ratio, target: ratioTarget, status: ratioStatus, deviation: null, ratioFromRecipe: D.ratio !== null });

  return { salts, profile, result: R, messages, ratio, ratioTarget, hl, split: !!p.split };
}

if (typeof module !== 'undefined' && module.exports) {
  module.exports = { calculateWaterSalts, WATER_SALTS };
}
