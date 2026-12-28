# Business rules and calculations

Put shared calculations in a module with a Node test (pattern
`brew-calculations.js`), e.g. `batch-report-calculations.js`. Reuse
`brew-calculations.js` for EBU and malt colour, `recipe-values.js` for value
lists and labels.

## Stage of a batch (view `batch_stages`)
Evaluated top-down, first match wins:

| Stage | Rule |
|---|---|
| `closed` | `batches.status = 'completed'` (history), or both filling report checks ticked: `filling_report_checked_at` and `mdrank_processed_at` (23-10), or all three documents uploaded on the Filling report: production order, filling order, filling report (23-10, `20261023140000_close_by_documents`) |
| `filled` | the batch has ≥1 `batch_hbts` and every one has a filling session with `is_hbt_finished`; or a transfer out has `empties_tank` ("Tank empty: this was the whole batch", 23-10) |
| `filling` | a `filling_sessions` row has `filling_date` (as HBT starts with the processing date) |
| `hbt` | a `processing_sessions` row has `processing_date` (also without brews, e.g. a split batch) |
| `barrel` | a log entry has the tag `to_barrels` ("To barrels"), until Processing has a date (23-10) |
| `lagering` | brewed (as fermentation) and lagering started: the earliest of the cellar-plan step with `starts_lagering`, the first log tag Cooling 16C or Cooling, `batches.lagering_started_at` ("Start lagering now", beer that arrives cold), and for a batch without brews of its own its first incoming transfer (23-10) |
| `fermentation` | number of brews with `brewing_ended_at` ≥ `batches.brew_count` rounded up (brew counts such as 3.33 occur); or, for a batch without started brews (a split batch), from its first incoming transfer (phase 8) |
| `brewing` | a brew has `mash_in_started_at` |
| `raw` | otherwise (batch report exists, not brewed yet) |

UI labels: Raw material preparation · Brewing · Fermentation · Lagering ·
On barrels · HBT · Filling · Filled · Closed. Active batches shows Fermentation and
Lagering as two rows of one "Cellar" block, and On barrels as its own block
under Filled.

- **Start date** = earliest `mash_in_started_at` of the batch; a split batch
  (no brew started): its first incoming transfer. Its Time 0 is that moment
  too, unless `batches.time_zero` is set.
- **End date** = the later of the two filling report checks. Empty for
  historical `completed` batches.

## HBT fills
One `batch_hbts` row = one fill of the tank, from empty to empty. Filling it
over more days is the same row with more filling sessions; the last session
ticks "HBT finished". A new row with the same tank only after that (26278).
Processing warns when "+ Add HBT" picks a tank whose fill is not finished.

## Transfer to another tank (Fermentation log)
The tag "Transfer" asks the tank the beer goes to (it becomes the batch's
LT), volume, O2 and CO2: `batch_tank_moves`, linked to the log entry's tag.
A split to another batch stays the Split / transfer popup (`batch_transfers`).
In the log a tank move shows as a short chip ("Processing GLT → LT58"), with
its measured values in grey under it; clicking the chip opens the popup with
the saved values to correct them (the LT follows a changed tank when it was
the LT; Jaap, 16-12).

**Transport TT60** (Jaap, 16-12): beer brewed in the Jopenkerk goes by the
TT60 truck to the Waarderpolder, where it always lagers on and is processed.
The tag "Transport TT60" (code `transport`) asks the tank it arrives in, at
the other site, and O2 and CO2 on arrival; no volume (no flow meter; one
trip, the batch is at most 60 hl). It is saved as a `batch_tank_moves` row
like Transfer and the tank becomes the batch's LT. From then on the tank
lists of the Fermentation log follow the site of the LT (`currentSite`), and
a Jopenkerk batch shows its LT next to the CKT ("after transport").

**Processing GLT** (Jaap, 16-12): the beer goes from one cellar tank to
another over the processing street (centrifuge, pasteuriser). The tag
"Processing GLT" (code `processing_glt`) asks the tank it went to (same
site), O2 / CO2, turbidity (EBC) and PU (`batch_tank_moves.turbidity_ebc`,
`.pu`); no volume. Saved as a `batch_tank_moves` row like
Transfer; the tank becomes the LT.

## Initials
Typed by hand on the Users page (required on the invite form), unique
ignoring case; no longer generated from the name (21-10).

## Ingredient snapshot and deviations
- Snapshot copies every `recipe_ingredients` row of the batch's recipe into
  `batch_ingredients` (`recipe_quantity = quantity = recipe value`, same for
  alpha/EBC). Only when the batch has none yet.
- A row **deviates** when: `quantity` ≠ `recipe_quantity`, or
  `recipe_ingredient_id` is null (added), or `is_removed`.
  Alpha/EBC differences are highlighted (amber) but are not stock
  deviations.
- Δ batch total per row, per unit (`batch-ingredients.js`, `amountBasis`):
  - malt: (quantity − recipe_quantity) × brew_count (kg/brew)
  - boil hops and dry hops: × brew_count (g/brew; dry hop per brew since 19-11, as in the Excel)
  - per hl (`g/hl`, `ml/hl`, `kg/hl`, `l/hl`, …): × total volume hl
    (brew volume × brew count)
  - per litre (`g/l`, `ml/l`, `mg/l`, `ppm` = mg/l): × total volume hl × 100
  - per brew (`g/brew`): × brew_count
  - other absolute units (`g`, `kg`, `l`, `hl`) on additions and yeast:
    batch total; no unit: no batch amount
- A row added in the batch shows under "Changes vs recipe" once it has an
  amount. Added and then removed = no change.
- Inventory effect text: order picking not complete → "Picking list updated";
  complete → positive Δ "Extra issue · <lot>", negative "Return to same lot ·
  <lot>". On a batch with `lots_from_stock` a changed amount after completion
  opens the line's lot popup; the difference is booked as a Correction.

## Order picking with lots (`order-picking.js`, batches with `lots_from_stock`)
- Lines: malt, boil hops, brewing additions, dry hops with an amount. A removed
  line stays in the list while it still has picked lots (to return them).
- Need = batch amount (`summaryAmount`); picked = sum of `order_picking`
  movements per lot, converted to the batch unit (`stock-units.js`).
- State per line: ok (exact, relative 1e-6), short, over, open (nothing
  picked), unit (lot unit does not convert), no_amount.
- Choosing a lot books the missing amount, capped at the lot's remaining stock
  (oldest best-before, then received date, first). Changing an amount books
  the difference; 0 or the bin returns everything to that lot.
- Reason: Normal addition before completion, Correction after.
- "Order picking complete": page needs every line ok; the database
  (`batches_order_picking_guard`) needs at least one positive pick per line.
- Database (`stock_movements_guard`): the line belongs to the batch, the lot is
  the same ingredient group, and a lot never goes below zero.
- "As needed" lines (no amount in the recipe, e.g. zinc sulfate;
  `isAsNeededLine`): pick a lot and type what was used; any amount counts as
  complete (`as_needed`), and an unpicked one does not hold up "Order picking
  complete" (the database guard already skips lines without an amount).
  Amount 0 means not used: a pick there must be returned.
- Accounting sign-off lists every book-out except Normal additions from order
  picking and yeast (`needsSignOff`).

## Lots of yeast and cellar additions (`addition-lots.js`, batches with `lots_from_stock`)
- Lines: yeast and cellar additions (`needsAdditionLot`), also "as needed" ones
  without an amount (e.g. Lactic Acid: the amount is typed in the popup); an
  amount of 0 = not used.
- Moment: yeast when "Pitched on" is filled in (Brewing; changing an existing
  date asks nothing); cellar additions at fermentation / lagering with the
  action tag that ticks off a plan step linked to them (`stepTickedBy`, or the
  steps chosen for an Addition tag); at processing with the tick per HBT.
- The popup proposes the oldest lots (best before, received) for the
  calculated amount, each up to what it has left (`proposeLots`): per HBT for
  per hl / l dosings once the HBT has a level, else the batch amount. Amounts
  can be changed; a lot never more than it has left (`lotRowsError`, and the
  database).
- Saving goes through one database function, so the tick and its lots are
  saved together or not at all: `tick_addition_with_lots`,
  `tag_log_entry_with_lots`, `set_yeast_pitched_with_lots`. Cancel = no tick.
- Removing the tick / tag or clearing the date returns the lots linked to it
  (`untick_addition_with_lots`, `untag_log_entry_with_lots`; reason
  Correction). Deleting a tick, tag, log entry or HBT with lots any other way
  fails (`addition_lots_delete_guard`).
- Source `addition`: needs accounting sign-off, except on a yeast line (also
  its return): yeast is booked in Mdrank with the other raw materials after
  brewing, like order picking.
- "Cellar adds completed" (Processing): every cellar addition and yeast line
  with an amount has lots (`requiresAdditionLot`, page check and
  `batches_cellar_additions_guard`); "as needed" lines do not hold it up.
- Overview: these lines show their lot codes; the button books an extra lot by
  hand (`book_addition_lots`), for an addition without a tick.
- A reason is required for every deviating row (UI blocks leaving it empty
  with an amber field; not a DB constraint).

## EBU and colour (Overview)
Use `brew-calculations.js` with the **batch** values (`alpha_pct`,
`quantity`, `color_ebc`), original extract from `recipe_specs` and boil
volume from `recipe_brewing_specs`. Same formulas as `recept-invoer.html`.
EBU total compared with `recipe_specs.bitterness` ± `bitterness_tol`.

## Additions ticked per brew / per HBT (Jaap, 22-10)
- Brewing tab, **Additions brewers**: a column per brew of the batch (Brew
  1, Brew 2 …, appears when a brew is added) with a tick box per addition
  line; a line "all in the first brew" has a box in Brew 1 only ("—"
  elsewhere). Processing: a column per HBT (refilled tank: "HBT16 · 01-10").
- A tick = a `batch_dosing_checks` row (who, when: the box's tooltip);
  untick deletes it. Edit rights for both. Deleting the addition line, the
  brew or the HBT deletes its ticks. Module `dosing-checks.js` (+ test);
  saving in `batch-report-cards.js` (`createDosingChecks`).
- `batch_ingredients.is_added` is something else: a line added to the batch
  versus the recipe.

## Brewing (per brew, grey/calculated)
- Evaporation % = (boil_end_extract − boil_start_extract) /
  boil_start_extract × 100 (extract-based, as in the mockup; compare with
  `recipe_brewing_specs` desired evaporation).
- Volume to GLT = brew_volume_hl + water_addition_hl.
- Extract to GLT = whirlpool_extract × brew_volume_hl / (brew_volume_hl +
  water_addition_hl).
- GLT total (running): volume = Σ volume to GLT; extract = volume-weighted
  mean of extract to GLT. No GLT pH: a pH cannot be averaged over brews
  (Jaap, 23-10); each brew keeps its own whirlpool pH.
- Total brewing time = brewing_ended_at − mash_in_started_at (minus pause, JK).
- **GLT total becomes the first fermentation log measurement** (extract)
  at Time 0 — offer it, do not duplicate it silently.
- Result per brew vs recipe: °P at GLT vs `recipe_specs.original_extract` ±
  tol; hl at GLT vs `recipes.brew_volume_hl` ± 0.5.
- **GLT total in spec** (Jaap, 23-10, the most important parameter): total
  extract vs `recipe_specs.original_extract` ± tol; total volume vs brews so
  far × `recipes.brew_volume_hl` ± 0.5 hl per brew. Shown as a verdict badge
  in the head of the Result card and per value in the total row.

## Time 0 and days
- Time 0 default = `brewing_ended_at` of the last brew; editable. Empty
  `batches.time_zero` means the default; `batch_stages.time_zero` gives the
  value in use.
- Day of an entry = (measured_at − time_zero) in days, 1 decimal.
- **The first measurement is always at Time 0** (Jaap, 20-10): added when the
  Fermentation log opens for an editor, **brewing is complete** (every
  planned brew has ended; a split batch without brews counts as complete)
  and the log has nothing at or before Time 0, with the GLT total of the
  brews (volume-weighted extract °P, no pH; comment "Time 0 · GLT total …
  hl"). It moves along when Time 0 changes — set by hand or because a later
  brew ends — and then gets the new GLT total; it cannot be deleted.
  (Until 30-10-2026 it could be made after the first brews and stayed
  behind: 26344, 26353, 26358, 26359 are corrected when the log is opened.)
- Recipe days (`recipe_process_steps.dry_hop_1_day`, `cellar_addition_day`)
  count from Time 0.

## Cellar plan generation (recipe → `recipe_cellar_steps`)
Function `generate_recipe_cellar_steps(recipe_id, reset_order)`, run on every
recipe save (after the plan the editor shows is saved by
`save_recipe_cellar_steps`). The **order comes from Settings › Cellar plan**
(`cellar_plan_parts`, drag and drop). Default order:

Each part has a **tag** (Settings, column Tag): the action tag that ticks
its step off. Defaults: Dry warm → Dry warm; Cold dry hop → "Cooling 16C"
for the cooling (the dry hop step stays Dryhopping); Cooling to lagering
temperature → Cooling; Sample to lab → Sample to lab; Dry hop at lagering
temperature → Dryhopping; timing values → Addition.

| # | Part | Generates |
|---|---|---|
| 1 | Dry warm (fixed) | if the recipe has `dry_hop` lines with timing `warm`: trigger extract = `recipe_fermentation.dry_hop_warm_extract_1` ± tol, indicative day = `dry_hop_1_day`; tag `dry_warm`; links the warm lines |
| 2 | With warm dry hop (timing) | one Addition step per cellar addition with this timing |
| 3 | During fermentation (timing) | idem |
| 4 | Cold dry hop above lagering temperature (fixed) | per `cold_X` with X > lagering temp (warmest first): "Cooling to X °C" (tag `cooling`; trigger final extract ± tol for the first cooling, else after previous) and "Dryhopping @X °C" (tag `dryhopping`, links the lines). Dry hops **without** timing get "Dryhopping · timing not set" here |
| 5 | After cold dry hop (timing) | Addition steps |
| 6 | Cooling to lagering temperature (fixed) | always; `recipe_fermentation.lagering_temp`; tag `cooling`; `starts_lagering` |
| 7 | Sample to lab (fixed) | always; tag `sample_lab` (decision #4: after the last cooling) |
| 8 | Dry hop at lagering temperature (fixed) | per `cold_X` with X ≤ lagering temp (e.g. `cold_2` at 2 °C): "Dryhopping @X °C" |
| 9 | Lagering (timing, on addition day) | Addition steps on `cellar_addition_day` |
| 10 | After de-alcoholisation (timing) | Addition steps |
| — | Processing, Inlet centrifuge, After centrifuge, HBT (timing, shows on Processing) | not in the plan |

Cellar additions whose timing is not a value in Settings (or empty) come last:
"Addition · …", "timing to check in the recipe". A final extract or warm dry
hop extract of 0 counts as empty.

**Timing values** (decision #5): the Timing of a cellar addition is a dropdown
in the recipe editor with the `addition_timing` rows of `cellar_plan_parts`
(code stored in `recipe_ingredients.timing`). Settings can add values (label,
shows on cellar plan / Processing, on the addition day), make them inactive,
and delete unused ones. The free texts of the recipes with a plan were
replaced by these values in phase 4 (review sheet; extra text moved to the
note).

**Regeneration**: a generated step (`is_generated`) is updated to the new
recipe data and keeps its place; a step changed in the editor keeps its text
and trigger (only its linked lines are refreshed); steps added by hand stay;
generated steps the recipe no longer asks for are removed. Each generated
step has a `generated_key` (`dry_warm`, `cooling_dry_hop:16`, `dry_hop:16`,
`dry_hop:unset`, `cooling_lagering`, `sample_lab`, `addition:<line id>`).
A new recipe version gets the plan of the previous version, then the
generator links it to the new lines. **Apply order to the recipes**
(Settings, `apply_cellar_plan_order()`) regenerates every recipe with a plan
with `reset_order`: all steps in the Settings order, a step added by hand
right after the generated step it followed. Planned batches without
fermentation log entries then get the new plan; batches with entries keep
their snapshot.

`recipe_process_steps` checkboxes are **not** used to decide (unreliable:
e.g. Mooie Nel has dry_hop_warm and bevasil false while the recipe uses them).
Steps are editable and reorderable in the recipe editor; edited steps get
`is_generated = false`.

## Cellar plan progress (batch)
- A tag that names a step (`fermentation_log_entry_tags.batch_cellar_step_id`)
  ticks off that step. The other tags are counted per tag, ordered by
  `measured_at`: the n-th of them ticks off the n-th step with that tag that
  no tag names (a tag twice on one entry counts twice).
- Adding the tag **Addition** while two or more Addition steps are open asks
  which steps are done with this entry: a checkbox list (with "Select all"),
  so several additions done in one go are logged at once. Each chosen step
  gets its own tag on the entry; its chip shows the step
  ("Addition · Super F"). Other tags (cooling, dry hop, …) follow the plan
  order without asking. The n-th occurrence of tag T ticks off the n-th
  `batch_cellar_steps` row (by `sort_order`) with tag T.
- Done step: green, ✓, date/time/initials of that log entry.
- First open step: orange, "next".
- Tasks x/y on the Active batches tile = done / total.

## Brewhouse design (recipe page, WP mash filter)
Brewcalc 1.00 in the recipe editor (Jaap, 23-10 / 03-11): card "Brewhouse
design" under Malt & Grains; calculation `brewhouse-design.js` (tested
against the sheet), card `recipe-brewhouse-design.js`.
- Inputs: the malts of Malt & Grains with the **extract %** and **malt
  equivalent** of their ingredient cards (empty malt equivalent = 1),
  Brouwsel (hl) as the target, the original extract (°P at the GLT), and from
  Brewing parameters mash thickness (l/kg, default 2.6), mash-in temp,
  desired evaporation (default 2 %) and mash filter chambers (default 27, the
  maximum and the most efficient). Own inputs, saved in `recipe_brewing_specs`
  (`design_*`): extract at casting (empty = original extract; higher means
  dilution water), **mash and filter loss % of the lab extract (default 7 %,
  measured ~7 % over 62 WP brews)**, whirlpool loss % (default 2) × hop
  factor (default 3; 2 for beers that are not hoppy).
- Stages: lab extract − mash and filter loss = extract at the start of the
  boil; no extract loss in the boil (measured ~0, only evaporation);
  **whirlpool dilution** a fixed 0.7 hl of water from the end of the boil to
  the whirlpool (Jaap, 03-11: 522 WP brews, −0.30 °P, middle half 0.3–0.9
  hl), so the boil ends ~0.2–0.3 °P above the casting °P;
  whirlpool and transfer loss = whirlpool loss % × hop factor (measured ~7 %).
- Load per chamber = Σ kg × malt equivalent / chambers; good at 32–38 kg
  (nominal 35). Volume to the GLT vs Brouwsel (hl): ✓ within ±0.5 hl.
- Sparge water from a water balance (water in the wort at the start of the
  boil + water held in the spent grains − mash water); Brewcalc's own sparge
  formula gives ~4 hl more than the brew logs.
- **Design the grist in %** (Jaap, 03-11): the % column of Malt & Grains is
  an input. Untyped it shows the share of the kg; a typed % stays until the
  kg are calculated. "Calculate malt kg for … hl" fills the kg from the %
  (together 100 % ±0.5) for Brouwsel (hl) at the original extract, whole kg;
  the brewer rounds off afterwards. With untyped % it scales the grist. "Apply to brewing parameters" fills mash water, cumm.
  sparging volume, boil volume, expected extract at start of boil, water
  addition (back-cooling) and final brew volume, plus the shared parameters
  that were empty. Nothing is saved until Save recipe.
- Not included (Jaap): lauter tun / JK, kettle limit, cooling, air, cellar
  losses (Recipe analytics › Losses). Later: real yield per recipe.

## Calculators (show only when relevant)
- Zinc sulphate (Brewing, Additions brewers; Jaap, 23-10): calculator button
  on the zinc sulphate line (ingredient name "Zinksulfaat…"). Calculated on
  brew day and added only on the first brewing day, all in one go in the first
  brew of that day: ml solution = 4 × brew volume hl × brews on the first day
  (typed in; the brew volume defaults to `recipes.brew_volume_hl`). "Apply to
  batch" stores it on the batch line: unit ml, quantity = total,
  `all_in_first_brew`, and the calculation as `deviation_reason` (so the
  Overview shows the same amount, with its reason). Zinc sulphate is always
  the last line of the additions (Brewing and Overview), under a thick line.
- Nagardo: recipe has an ingredient named Nagardo. Weight g = volume l ×
  ppm / 1000; water l = weight / 10 (1 % solution).
- PGA/alginate: recipe cellar addition PGA/alginate. Volume before centrifuge
  l = rate l/hl × volume l / 100; alginate g = that × 0.02 × 1000; hot water l
  = same volume.
- Nano Flavor de-alcoholisation (Jaap, 28-12; Excel "Nano calculations"):
  for batches whose plan has a step with the tag with function `nano_flavor`
  ("Nano started"); adding that tag opens it. One run per batch
  (`batch_nano_runs`, readings in `batch_nano_readings`).
  Pre-concentration: volume to remove hl = volume − (rest extract × volume)
  / target rest extract. Dialysis: LINEST of ln(alcohol) against OGW added
  over all readings gives slope k and intercept b; total OGW = ln(target
  alcohol / e^b) / k; remaining = total − OGW added now; hours = remaining /
  permeate flow; finish = now + hours. Target rest extract and target alcohol
  default to the specification (final extract, alcohol).
  (`nanoVolumeRemoved`, `nanoDialysis` in fermentation-log.js.)
- "Save to log" adds a log entry with tag Addition and the calculated text.

## Dosed amounts of cellar additions (Jaap, 16-12; `dosed-amounts.js`)
- The Overview's batch amount is the plan (ratio × brews × brew volume, e.g.
  3 × 40 hl). Because of losses the real dose differs a little, so the
  Additions Cellar card has a **Dosed** column next to it; amber with
  "differs from plan" when it differs by more than 0.5 %. The ratio on the
  line stays (the calculators read it).
- Where the dose comes from:
  - Nagardo: Σ of the checked calculations per HBT (`batch_hbts.nagardo_*`,
    end volume × ppm).
  - PGA / alginate: Σ of the calculations marked done per HBT
    (`batch_hbts.alginate_*`, estimate × l/hl).
  - Additions at processing, ticked per HBT: per tick the changed amount,
    else ratio × the HBT's end level (a batch total counts once).
  - Additions at fermentation / lagering: once the plan step linked to the
    line is ticked off by its tag, the changed amount, else the plan.
- A ticked addition counts at its calculated amount. Only when the operator
  changes the amount (field under the tick on Processing, or in the Done
  column of the cellar plan in the Fermentation log) a row is stored in
  `batch_ingredient_dosings` (per tick or per log entry tag; removing the
  tick removes it; setting it back to the calculated amount deletes it).
- Nothing ticked or calculated yet: the column shows "—".

## Processing / HBT
- Duration = end_time − start_time (an end before the start runs past
  midnight).
- **Minimum maturation** (check before processing, ticked automatically):
  days since lagering started (`batch_stages.lagering_started_at`) ≥
  `recipe_fermentation.lagering_time`. Not ticked while lagering has not
  started or the recipe has no lagering time.
- Cellar additions with a timing that shows on Processing (Settings › Cellar
  plan) are in the card **Additions processing · per HBT** (22-10; before:
  bullets under "From recipe", which keeps
  `recipe_process_steps.processing_comment`): rate, timing, batch amount and
  a tick box per HBT (`batch_dosing_checks`); under each box the amount for
  that HBT (rate × its end level) when the rate is per hl / l. "n/m added".
- **Calculators per HBT** (Jaap, 15-12; before: one pair in the session
  header). Each HBT block has Nagardo and PGA / alginate buttons when the
  batch has those cellar additions. The ratio is the batch line on the
  Overview (Nagardo mg/l = ppm, alginate l/hl) and cannot be changed on
  Processing.
  - **PGA / alginate** goes in while filling: the operator enters the
    volume (hl), an estimate from the planning. Pre-solution l = l/hl × hl,
    alginate g = pre-solution × 20, hot water l = pre-solution. **Done**
    stores the volume, ratio, who and when (`batch_hbts.alginate_*`) and the
    button turns **green** (no sign-off; Jaap, 15-12). "Start again" clears
    it (audit trail).
  - **Nagardo** is dosed once the HBT is full: volume = the HBT's end value
    (hl × 100 l). Weight g = l × ppm / 1000, water l = weight / 10 (1 %).
    1. Two people check the calculation: "Sign" fills in the logged-in user,
       the name can still be changed (two people on one account); two
       different names are required. "Save check" stores the volume, ratio,
       both names and the time (`batch_hbts.nagardo_*`): the button turns
       **orange**.
    2. The operator weighs out the Nagardo with the lab; the lab person
       signs and "Save weighing": the button turns **green**.
    If the end value or the ratio changes after the check, the button shows
    a warning and the popup asks to check and sign again ("Start again"
    clears the signatures; recorded in the audit trail).
- HBT end value = last `hbt_readings` row (by `sort_order`) of that HBT that
  has a level (a new row still being filled in does not count yet).
  Total end volume = Σ end levels.
- **Same HBT twice** (Jaap, 21-10): a tank can be filled, emptied and filled
  again for one batch; each fill is its own HBT row. The pages then name it
  with the day it was filled: "HBT16 · 01-10" (the first processing date of
  the sessions its readings belong to, else the day the row was made;
  "(2)" for a second fill that day, "(fill 2)" without a day). A tank used
  once keeps its plain code. "+ Add HBT" also offers a used tank ("fill
  again"). In the Split / transfer popup the tank is one "from" tank with
  the end value of its latest fill.
- CO2 status per reading: spec by `co2_target` from `recipe_specs`
  (bottle `co2_bottle` ± `co2_bottle_tol`, can `co2_can` ± `co2_can_tol`,
  keg / tank `co2_keg` ± `co2_keg_tol`; a text tolerance such as '-' = 0)
  → OK / High / Low. (Until 29-10-2026 read from the duplicate, mostly empty
  CO2 columns of `recipe_packaging`.)
- Red markers: O2 ≥ HBT spec (50 ppb), start turbidity and avg turbidity >
  `recipe_fermentation.turbidity_after_separation`, avg PU outside
  `pasteurization` ± tol.
- **Cellar loss** = volume into GLT (GLT total of the brews) − splits from
  GLT/LT (transfers whose from-tank is not one of the batch's HBTs) − total
  HBT end volume. Negative → red warning "More out than in — check splits and HBT
  volumes".

## Filling
- Quality / Cpk over all filling measurements of the batch; limits from
  `recipe_packaging` (TPO, HSO, DO, keg O2) and `recipe_specs` (CO2 bottle,
  can and keg; bottle and can are separate quality rows, each over the
  sessions of that package). Cpk ≥ 1.33
  green, ≥ 1 amber, < 1 red. (Formula in mockup `Filling.dc.html`.)
  Built in `filling.js`: a maximum (TPO, HSO, DO, keg O2) is "< limit"; when
  the recipe has no value the house limit is used (TPO 100, HSO 50, DO 50,
  keg O2 50 ppb, marked "house limit"); CO2 = spec ± tolerance, no Cpk
  without a recipe spec. Cpk = min(hi − mean, mean − lo) / 3σ (sample σ),
  estimated share in spec from the normal distribution; at least 2 values.
- Out-of-spec measurement cells are red with the same limits.
- **Day number** = day of the year, three digits: 1 January = 001 …
  31 December = 365 / 366 (Jaap, 20-10); shown for today and per filling
  session date.
- A new filling session takes today, the first HBT that is not finished, and
  its package when the HBT has one format. "Filled by" = who added the
  session (`created_by`). "HBT finished?" needs an HBT.
- HBT finished: an HBT is finished when any of its filling sessions has
  `is_hbt_finished`.

## Filling report — volume balance
Brewed into GLT → − splits from GLT/LT → − cellar loss → = in HBT after
processing → − splits from HBT → − packaged (bottle, can, keg) → = filling
remainder/loss (% of available for filling; ≤ 3 % green). Pie chart of
the shares of the GLT volume: bottle, can, keg, splits, cellar loss, filling
remainder.
- Brewed into GLT = the GLT total of Brewing (brews with a volume and an
  extract); in HBT = Σ HBT end values (Processing); a split from one of the
  batch's HBTs is "from HBT", any other split "from GLT / LT".
- Packaged per type = Σ count × litres per article, by the article's
  package (bottle, can, keg, tank: tank beer for the Jopenkerk, own pie part). Negative parts (more out than in) count 0 in the pie; the cellar
  loss row turns red with "More out than in".
- Per session: book in = count per article (litres = count × litres per
  article); book out = materials used. Expected per material = Σ count ×
  BOM quantity of the booked articles; loss = used − expected (> 0 amber:
  material lost; < 0 red: check the count; 0 green; "—" while used is
  empty). Filled litres against the session volume (Filling tab): ±3 %
  green. Module `filling-report.js`, test `tests/filling-report.test.js`.
- Summary: produced per SKU (= per packaging article, open-questions #13),
  the splits, totals, and the materials over all sessions.

## Recipe analytics — Losses
Page `recipe-analytics.html` (Analytics › Recipe analytics), module
`recipe-losses.js`, test `tests/recipe-losses.test.js` (Jaap, 23-10).
- Per batch the volume balance of the Filling report (above), from the view
  `batch_volume_balance` (one row per batch, same rules as `volumeBalance()`).
  Only **closed** batches (`batch_stages.stage = 'closed'`) count.
- **Processed** = into GLT + received from splits − splits from GLT / LT.
  Cellar loss, filling loss and total loss are shares of the processed
  volume, so cellar % + filling % = total %. Over several batches the loss
  is **pooled** (Σ lost hl ÷ Σ processed hl), not a mean of percentages.
- Brewhouse loss is not included: losses start at the GLT. (Later: extract
  loss, once every malt has its extract in the database.)
- A recipe = all its versions (`recipes.recipe_group_id`); a split recipe
  (e.g. Mooie Nel Guava Passionfruit Split) is a recipe of its own.
- **Data checks** (in this order; tolerance 0.5 hl):
  - *No brew volume*: nothing into the GLT and no beer received.
  - Nothing packaged and nothing split from the HBT: *fully split* when the
    splits from GLT / LT are ≥ 80 % of what went in (a base beer: not
    counted, no warning), *more out than in* when the splits are more than
    went in, else *not packaged, not split*.
  - *More packaged than in the HBT*: packaged + splits from the HBT more than
    the HBT end levels, or an HBT without an end level.
  - *More out than in*: negative cellar loss.
  - *Loss over 30 %* of the processed volume.
  Batches with a warning are left out unless "Include data warnings" is
  ticked; the Data checks tab lists them with a link to the batch
  tab where the data is fixed.
- Filters: year (from the batch number, `26xxx` = 2026), batch size (1–3
  brews, 4+ brews, from splits = 0 brews).

## Recipe analytics — Brewhouse efficiency
Page `recipe-analytics.html` (sidebar: Brewhouse efficiency), module
`brewhouse-efficiency.js`, test `tests/brewhouse-efficiency.test.js` (Jaap, 23-10).
- Per **finished brew** (`batch_brews.brewing_ended_at` set), any batch stage.
- Extract in the wort, kg = **Volume brew** (the real volume from the
  brewhouse) × 100 × SG × whirlpool °P / 100, SG = 259 / (259 − °P).
- Malt potential, kg = Σ malt kg per brew × `ingredients.extract_pct` (the
  supplier CoA value, as is). Malt amounts are per brew.
- **Brewhouse sugar** = a brewhouse or boil addition whose ingredient has an
  extract % (Additives has the Extract % field since 23-10). kg per brew as
  "Weigh for this brew" (`brewAmount()`: kg/hl × the recipe brew volume, g per
  brew; a batch total is spread over the brews). Its extract (kg × extract %)
  is taken out of the wort extract first, so the efficiency is that of the
  malt and recipes with and without sugar compare on one scale. A line without
  an amount ("Suiker!") is a comment and is skipped. Cellar sugars do not count.
- **Efficiency** = (wort extract − sugar extract) ÷ malt potential. Over brews
  it is pooled (Σ ÷ Σ); the spread is the SD of the brews.
- **Data checks** (in this order): no Volume brew or whirlpool °P; no malt;
  a malt without extract %; a sugar not in a weight unit; efficiency below
  70 % or above 100 %. Left out unless "Include data warnings" is ticked.
- **Steps** (Jaap, 28-10), extract (kg) at three measuring points, volumes as
  read (Volume start boil and Volume whirlpool ≈ 80 °C, Volume brew ≈ 20 °C;
  wort shrinks ≈ 3 % from 80 to 20 °C, so Filtration reads ≈ 3 % high and
  Whirlpool ≈ 3 % low, the total is not affected; noted on the page):
  - **Filtration** = extract at boil start (Volume start boil × °P start boil)
    ÷ malt potential;
  - **Boil** = (extract at whirlpool (Volume whirlpool × whirlpool °P) − sugar
    extract) ÷ extract at boil start;
  - **Whirlpool** = (extract in Volume brew − sugar) ÷ (extract at whirlpool −
    sugar). Sugar goes in during the boil, so it comes off from there on and
    Filtration × Boil × Whirlpool = the efficiency.
  Over brews pooled the same way, over the counted brews that have all three
  points; ± is the spread per brew. "Where the malt extract goes" splits the
  malt potential into in the wort and lost in filtration, boil, whirlpool (a
  boil above 100 % shows as a gain). No checks on the steps yet (Jaap, 28-10).
  Screens: the chain and the split on All recipes / One recipe, step columns
  in the tables, the split per recipe on Compare; chips Total / Filtration /
  Boil / Whirlpool switch the per-brew dot charts.
- **Marked as good** (Jaap, 27-10): the 70–100 % limits stay, so every brew
  outside them is checked. One that is right after all (e.g. a high-gravity
  brew at 60 %) is marked as good on Data checks with a reason
  (`batch_brews.efficiency_accepted_*`); it then counts again and is listed
  under "Marked as good" (reason, by, on, Undo). Only the out-of-range check
  can be marked; missing data must be fixed. Marking needs edit rights on
  batches.

## Received beer (not brewed here)
- Beer brewed by another brewery that Jopen only processes and fills (Jaap,
  11-12). Batch creation option "Received beer (not brewed here)":
  `batches.is_received_beer`, always 0 brews (check constraint). The brewer
  is the recipe's (`recipes.brewery_id`); each external beer has its own
  recipe under that brewer.
- One delivery per batch: `batches.received_at` and `received_volume_hl`,
  filled in on the Overview. `batch_stages` counts the delivery as incoming
  beer, like a split: on arrival the batch is in Lagering (into GLT / LT), or
  Processing takes it straight to HBT; dosing, cellar loss and the volume
  balance use the received volume.
- Brewing tab: "Not brewed here" instead of the brew forms. Filling report
  balance: "Received from <brewer>" instead of "Brewed into GLT". Recipe
  analytics: filter "Received beer", kept apart from "From splits".

## Transfers (splits)
- A transfer reduces the source volume and adds an incoming line on the
  receiving batch from `transferred_at`.
- New batch from split: next sequential batch number, brew count 0, recipe
  must exist; its ingredients are dosed on the **total** volume (Σ incoming).
- Built (phase 8), `split_batch()` (one transaction, rights of the user):
  - destination **new**: the next number of the year = highest
    `YY` + 3 digits + 1 (e.g. 26351 → 26352), name = recipe name, 0 brews,
    status planned; the insert trigger snapshots its ingredients and cellar
    plan; **batch**: an existing batch by number (not itself); **discard**:
    reason required.
  - always a log entry on the source batch at the transfer moment, tag
    Transfer, text "Transfer · 20.0 hl from GLT7 to new batch 26352 (Nel
    Framboos) · comment".
- **Dosing volume** (Jaap, 20-10) = brews × brew volume + Σ incoming
  transfers (`batch_stages.incoming_volume_hl`); per-brew amounts (malt,
  boil hops) follow the brews only. Batches with a fractional brew count
  (3.33, the old workaround) keep dosing on it; do not record a split into
  such a batch as well (it would count twice).
- **Base beer** in a recipe: `addition_type = 'base_beer'`,
  `source_recipe_group_id` = the source beer over all its versions,
  quantity = share in % (> 0, ≤ 100), no ingredient. The popup compares the
  incoming beer per recipe group with the shares (expected hl = share ×
  total incoming) and warns when the source beer is not a base beer of the
  receiving recipe (a warning, not a block).
- Cellar loss and the volume balance count the incoming beer with the GLT
  volume ("+ In from splits"); the pie shares are of brewed + received.
- Popup: "<tank> after transfer" = the volume in the tank (GLT total +
  incoming, or the HBT end value) − transfers out of it − this one.
- Deleting a transfer keeps a batch made by the split and the log entry.
- Deleting a batch (Batch creation): a batch that received beer from a split
  cannot be deleted while that transfer exists; the message names the source
  batch, volume and date (and stock movements, the other block). Deleting a
  source batch deletes its transfers out; the confirm question names the
  receiving batches.
- Module `splits.js` (next number preview, log text, tank after transfer,
  base beer check), test `tests/splits.test.js`; dosing in
  `batch-ingredients.js` (`dosingVolumeHl`, `amountContext`).

## Needs attention (!) on Active batches
To be defined by Jaap (open-questions). Mockup examples: overdue cellar step,
lab result missing, lagering longer than spec, release pending > n days, brew
tomorrow and not picked. Tile shows its two normal status lines plus a red
third line with the reason.
