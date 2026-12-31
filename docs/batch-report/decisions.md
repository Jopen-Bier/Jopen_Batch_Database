# Decisions

Agreed with Jaap. Date = when decided. Do not change without asking.

## Scope and rollout
| Date | Decision |
|---|---|
| 07-10 | Batch report goes fully English (UI). Doubtful label translations go to Jaap first. |
| 08-10 | Mockup first; the team reviews the mockup before a phase is built. |
| 15-10 | Batch creation keeps the current Excel flow until the digital report has been tested, also administratively. |
| 19-10 | The 2026 batches are imported from their Excel reports, **after** all phases are built (phases.md, "Import 2026 batches"). Older batches are not. |
| 15-10 | **No pilot flag**: every batch gets the digital tabs, filled in voluntarily next to Excel. |
| 15-10 | Build in process order: foundation → navigation → Overview → Brewing → Fermentation log → Processing → Filling → Filling report → Splits. |
| 16-10 | Built with Claude Code, phase by phase, branch + PR; design stays in the chat. |

## Data model
| Date | Decision |
|---|---|
| 15-10 | **Initials** (paraaf) and operator come **from the login**: rows store `created_by` (uuid → `users`). Initials = first letter of first name + first letter of the last word of the name, stored in `users.initials` (filled by trigger, overridable). Every person who fills in data gets their own account (Jaap arranges this). |
| 15-10 | **Ingredient snapshot at batch creation**: recipe ingredients are copied to `batch_ingredients` when the batch is inserted (DB trigger, so `batchcreation.html` needs no change). Existing batches get their snapshot on first open (idempotent function). |
| 15-10 | Tank master list (`tanks`) with type, number, location, volume (list from Jaap, see `data-model.md`). |
| 19-10 | All HBTs are at WP; a CKT is a combi tank (fermentation and lagering). |
| 19-10 | Beer risk / beer status lists = the values in the existing recipes (already in `recipe-values.js`). |
| 19-10 | **Batch-level fields are columns on `batches`** (Time 0, GLT/LT, order picking complete, tasting, …) — no separate 1:1 table. |
| 19-10 | **One permission module for the whole batch report: `batches`** (renamed "Batches & batch reports"). All new batch tables use `can_view/can_edit/can_delete('batches')`. |
| 19-10 | **Stage of a batch is derived** in view `batch_stages`, never stored. `batches.status` stays `planned`/`completed`. |
| 19-10 | GLT / CKT is chosen on the brew day: `batches.glt_tank_id` built in phase 3 (not 4). |
| 19-10 | Brews needed = `brew_count` rounded up. A fractional brew count (3.33) is a dosing factor of a split batch (e.g. 130 hl ÷ 40 hl per brew), not physical brews; such batches get no brews. |
| 19-10 | "Pitched by" (`batches.yeast_pitched_by`) is a user; default the person who fills in "Pitched on". |
| 19-10 | Brewers get delete rights on batches (role matrix), consistent with edit (Jaap). |
| 19-10 | **Lots per batch ingredient come from `stock_movements`** (consumption booked on the batch). No separate lot table. Corrections after deviations are stock movements with `is_correction` (existing accounting sign-off). *(14-12: now `reason = 'correction'`; see 14-12.)* |
| 19-10 | HBT tables: `batch_hbts`, `hbt_readings`. `hbt`, `glt`, `lt`, `ckt` are kept as lowercase plant abbreviations. |
| 09-10 | Dry hop and cellar amounts in the recipe are batch totals. (Dry hop: replaced on 19-11, see below.) |
| 09-10 | Volume tolerance ±0.5 hl. HBT end value = its last reading. |

## Fermentation / cellar
| Date | Decision |
|---|---|
| 08-10 | Fermentation log actions are **tags** managed in Settings (more will be added). |
| 08-10 | **Cellar plan from the recipe**, ticked off by action tags: the n-th time a tag appears in the log ticks off the n-th plan step with that tag. Steps are generated from recipe data by fixed rules (business-rules.md), editable in the recipe editor, snapshotted into the batch. |
| 08-10 | Days in the recipe count from **Time 0** = last brew in the tank. |
| 08-10 | Calculators (Nagardo, PGA/alginate, dealcoholisation/Nano Flavor) only show when the recipe has that ingredient/process. |
| 13-10 | Removing a tag from a log row asks for confirmation. |
| 20-10 | A tag can be put on one log entry more than once (several additions the same day). |
| 20-10 | With several open Addition steps, adding the Addition tag asks which step it is (Jaap). |
| 19-10 | Lagering starts when the cellar plan step "Cooling to [lagering temp]" is done; setting an LT does not count. |
| 19-10 | Sample to lab comes after the **last** cooling. |
| 19-10 | Cellar additions go to the cellar plan or to Processing **by keywords** in their timing; the timing texts are streamlined to standard values (business-rules.md). |
| 19-10 | No four-eyes check for Nagardo for now. |
| 20-10 | The order of the cellar plan and the timing values of cellar additions are managed in **Settings › Cellar plan** (drag and drop; "Apply order to the recipes"). Sample to lab always right after cooling to the lagering temperature; a cold dry hop at the lagering temperature comes after the sample. |
| 20-10 | Each cellar plan part has its own tag (Settings); the cooling before a cold dry hop uses the milestone tag "Cooling 16C". |
| 20-10 | The fermentation log always starts with the Time 0 measurement (GLT total from Brewing). |
| 20-10 | Recipe editor: Process steps block removed (values kept in the database), Cellar plan right after Additions Cellar; the recipe overview shows the cellar plan instead of the process steps. |
| 20-10 | Lists (All batches, Active batches) open a batch on the tab of its stage. |
| 20-10 | Timing of cellar additions = dropdown of standard values (review sheet approved, extra text moved to the note); new value "With warm dry hop". Recipe data fixes from the plan review (lagering temperatures, dry hop timings) done in the phase 4 migration. |
| 19-10 | The cellar plan regenerates from the recipe data on every recipe save; steps changed or added by hand are kept. The batch keeps the snapshot it got at creation. |

## Processing / filling
| Date | Decision |
|---|---|
| 20-10 | Minimum maturation is ticked automatically: days since lagering started ≥ the recipe lagering time. Labels Discharges / Interval (min) and Standpipe / Bottom valve stay as in the mockup. |
| 20-10 | Filling: day number = day of the year (001 … 365/366). Specs without a recipe value use the house limits (TPO 100, HSO 50, DO 50, keg O2 50 ppb) until the specs come from the spec bible (next step); CO2 has no Cpk without a recipe spec. |
| 20-10 | Packaging: no neck labels anymore; the Global Keg is not in the list (Jaap, rooktest phase 7). |
| 20-10 | Filling page: a good basis, to be fine-tuned with the filling department; fill tube detection checks only for bottles (not keg / can) — later (Jaap). |
| 20-10 | Filling report: articles, materials and the bill of materials are master data in Settings, seeded with the mockup list; the session volume (Filling tab) is what was taken from the HBT, the booked articles give the packaged litres. SKU in the Summary = packaging article until open-questions #13 is answered. |
| 22-10 | Additions are ticked off per brew (Additions brewers) and per HBT (processing additions), a column per brew / HBT (Jaap). |
| 21-10 | The Filling report holds three documents per batch: Production order, Filling order, Filling report (one file each), plus any number of Other documents; the Filling and Filled tiles count them (Jaap). |
| 23-10 | Zinc sulphate gets a calculator on Brewing (4 ml × hl × brews on the first day, all in the first brew); the result is written to the batch line, so the Overview shows it too. Zinc sulphate is always the last addition, under a thick line (Jaap). |
| 23-10 | Processing layout: Additions processing takes the place of Comments processing; Comments processing goes under Tasting (Jaap). |
| 23-10 | Brewing: the GLT total shows whether it is in spec (extract and volume); no total pH, a pH cannot be averaged (Jaap). |
| 21-10 | The same HBT can be used more than once on one batch (filled, emptied, filled again over the processing days); a refilled tank is shown with the day it was filled (Jaap). |
| 13-10 | Processing session = start measurements only (centrifuge in/out, start flow, start turbidity). Lagering block removed. Pasteurised-with / avg temp out / avg turbidity removed from the session. |
| 13-10 | Per HBT, operator enters averages: in-line O2, PU, turbidity, flow — **one set per HBT**, also when it was filled over two sessions. |
| 13-10 | HBT blocks stacked (full width). |
| 13-10 | HBT **release**: operator ticks "released" after the release e-mail (QA releasing directly in the app: maybe later). |
| 13-10 | Filling session has "HBT finished?"; all HBTs finished → batch moves to Filled. |
| 15-10 | Consumption block removed from Filling. Net contents, OEE and contents check removed earlier. |
| 15-10 | "Processing loss" is called **Cellar loss**. Volume balance shown as a pie chart. |
| 13-10 | Every row and input can be deleted; delete asks for confirmation, then a toast with Undo. |
| 26-11 | Filling: the package list always offers bottle / can / keg / tank, not only the formats planned on Processing (those are marked "planned"); last-minute changes happen (wishlist, Jaap). |
| 30-11 | Documents move from the Filling report to their own last tab, **Documentation** (same types: Production order, Filling order, Filling report + Other). The closing rule stays: both Filling report checks, or all three documents uploaded (Jaap). |

## Splits / transfers
| Date | Decision |
|---|---|
| 20-10 | Base beer in a recipe references the source beer by **recipe group** (all versions), with a share in %. Batch volume = brews × brew volume + volume added from splits; additions are dosed per hl on that volume (no fractional brew count for new splits). |
| 20-10 | Split / transfer is one database call (`split_batch()`): new batch with the next number of the year, the transfer and the Transfer log entry together. A split batch is "brewed" from its first incoming beer (Fermentation, Time 0 = that moment). |
| 20-10 | A source beer that is not a base beer of the receiving recipe gives a warning in the popup, not a block (blends change). |
| 13-10 | One **transfer** record links source and receiving batch; shown on Fermentation log, Processing and Filling report (same record). |
| 13-10 | A split to a new product (incl. barrel aging) always gets a **new sequential batch number** (never a suffix), 0 brews. The recipe must already exist. |
| 13-10 | Dosing of the new product's ingredients is on the **total volume** of the new batch. The **transfer moment** is when the volume counts. |
| 13-10 | Several source beers → one "base beer" line per source. No indicative specs. |

## Overview / ingredients
| Date | Decision |
|---|---|
| 13-10 | Everything on the Overview ingredient cards stays editable per batch (amounts, alpha, EBC, add/remove rows); the recipe stays unchanged. Deviations are listed with a required reason. |
| 13-10 | A stock return after a deviation always goes back to the **same lot**. |
| 13-10 | "Order picking complete" checkbox on the Overview; turns the Raw-material tile green. |

## Navigation
| Date | Decision |
|---|---|
| 14-10 | Home group "Batch reports" with three tiles in this order: Batch creation, Active batches, All batches. |
| 13-10 | Active batches: full-width blocks per stage (Raw material prep., Brewing, Cellar [Fermentation + Lagering], HBT, Filling, Filled), compact tiles sorted by **tank number**. Each tile always shows two status lines; an issue adds a red "!" badge plus a third line explaining it. |
| 13-10 | Stage rules: see business-rules.md. |
| 14-10 | All batches: table with batch number, name, version, status (stage), start date, end date. |
| 23-10 | Active batches: the stage pills at the top are filters, several at once; only the chosen blocks show (Jaap). |
| 19-10 | All batches always shows all batches (no Active/Closed toggle); active batches are on Active batches. |

## Recipe / brewhouse design
| Date | Decision |
|---|---|
| 23-10 | Brewcalc goes into the recipe page, simplified to the WP mash filter: right volume at the right °P with a good filter load. JK, kettle limit, cooling and air are left out (Jaap). |
| 23-10 | 27 mash filter chambers is the maximum and the most efficient; fewer is possible but kept to a minimum (Jaap). |
| 23-10 | Lab yield from the ingredient's extract %; the malt equivalent (filter load) is stored per ingredient (Jaap). |
| 03-11 | Malt equivalent is a field on the ingredient card, shown for categories with the Settings switch "Malt equivalent" (Malt/Grain); not required (Jaap). |
| 03-11 | Mash and filter loss starts at 7 % of the lab extract; the whirlpool loss stays Brewcalc's 2 % × hop factor (Jaap). |
| 03-11 | A recipe's grist can be designed in %: the brewer enters the % per malt, the Brewhouse design card calculates the kg for Brouwsel (hl) at the original extract; the brewer rounds off (Jaap). |
| 03-11 | Whirlpool dilution (water from the end of the boil to the whirlpool) is a fixed 0.7 hl in the brewhouse design, not a per-recipe input (Jaap). |
| 03-11 | User-defined ingredient specifications: not now, later when really needed (Jaap). |
| 04-11 | Packaging is its own database (Databases › Packaging, tabs SKUs and Materials), out of Settings, with its own permission module `packaging` (admin and Head brewer for now). Materials get a category and a reorder level to prepare packaging stock keeping. On the Filling report "Used" stays empty next to Expected: the operator fills in the real count, so losses stay visible. |
| 10-11 | The Addition step chooser allows several steps at once (checkboxes + Select all): additions often go in together (Jaap). |
| 10-11 | Suppliers become a fixed list (Settings › General › Suppliers), step 1 of Contracts: names cleaned up with Jaap (YCH/Yakima → Yakima Chief Hops, BarthHaas, SBI, …); the supplier text columns reference `suppliers(name)` on update cascade; supplier mandatory on Book in material, plus order date and order number. Contracts will count a book-in against the oldest open contract (for now). |
| 10-11 | Contracts (Inventory › Contracts): contract per supplier with ingredient lines (amount, unit, price); a book-in counts automatically against the oldest started line of that supplier and ingredient with an open amount (order date, else received date), else the newest (going over is allowed). End date not checked yet; old book-ins stay unlinked. Stock overview shows a Contract button with the open amount. |
| 19-11 | Dry hop amounts in the recipe are per brew, like boil hops: the batch total is amount × brews, as in the Excel batch report (Citra T45 7,500 g × 8 = 60 kg). Applies to the Batch column, Hops total weights, deviations and the picking list. Cellar additions stay batch totals. |
| 08-12 | A book-in can be edited (Stock overview › lot › Edit booking) and, while nothing is booked out of it, deleted. The unit is locked once something is booked out (book-outs are in the lot unit). Contracts follow automatically; the contract line is picked again when supplier, ingredient or order date change, or the unit no longer converts. |
| 08-12 | Salt additions in recipes (Calcium Chloride, Calcium Sulfaat, Magnesium Sulfaat, Natrium Chloride) are whole grams per hl; a dose below 0.5 g/hl keeps 1 decimal so it does not disappear. The water salts calculator writes them that way; existing active and draft recipes rounded once, archived versions unchanged. |
| 08-12 | Overview › Batch: "Order picked by" (dropdown of active users) below the order picking date. It is `batches.order_picking_completed_by`: ticking "Order picking complete" without a choice fills in whoever ticks; unticking keeps the picker. |
| 08-12 | Active batches: a batch in HBT or Filling whose "GLT empty?" is not Yes also shows under Lagering (partly processed); a batch filled from several HBTs also shows under HBT until every HBT is finished. Its stage does not change; the extra card is dashed with "also <stage>". Filled batches are left out. (`alsoInStages()` in batch-stages.js) |
| 09-12 | QA intake control: a CoA can be attached to a book-in (Book in material or Analytics › Quality Assurance › Intake control); it is an ingredient document of type CoA with lot_id (one per book-in), also on the ingredient card with the lot code. QA signs off (CoA required) or rejects (reason) with name and time; new right "QA sign-off"; CoA upload with inventory edit rights; a new CoA restarts the review. The incoming check of the raw materials person (damage / leakage) stays separate. Intake control lists book-ins from 25-11-2026. Analytics' first tab is now Quality Assurance with sub-tabs Intake control, Product sheets, Allergens. |
| 11-12 | Ordering materials: Inventory › Order materials (one supplier, materials + amounts, order number typed with a grey suggestion yymmdd + initials + order of the day, not unique) saves the order and opens an Outlook email (two buttons: Dutch / English) to the supplier's Orders contact (new choice on the supplier's contacts), else the main contact. Inventory › Ordered materials lists the orders with a computed status (In order / Partly delivered / Delivered / Cancelled); per line Book in opens Book in material prefilled (ingredient, supplier, order date, order number, open quantity, unit) and links the lot to the line. Partial deliveries stay open (orange ~) until the ordered amount is booked in or the line is closed by hand. Cancel (with reason) instead of delete, only while nothing is booked in. Rights: Inventory. No prices on orders. |
| 11-12 | Order materials: "Edit email" changes the standard order email per language for everyone (order_email_templates; placeholders {contact} {lines} {order_number} {delivery_date} {sender}; {lines} required; "Standard text" puts the built-in text back). A single email can still be changed in Outlook. "Order without email" saves the order only, for materials ordered in a webshop. |
| 11-12 | Transport tank: beer processed straight into a transport tank is a separate choice on Processing ("Transport tank": TT60, own; TTxx, external, 240 hl), not an HBT with "Intended for: Tank" (that choice is gone for HBTs). Same readings and Release; CO2 target fixed to tank (keg spec). The filling session (date = processing date, volume = end value, finished) and the filling report line (TT60 → Tank beer Jopenkerk, TTxx → Tank beer external, 1 count = 100 l) are made and kept up to date automatically; nothing to enter on Filling or Filling report. A batch can have HBTs and a transport tank. |
| 14-12 | Order picking with lots from stock (batches from 14-12-2026, `batches.lots_from_stock`): malt, boil hops, brewing additions and dry hops get their lots on the batch Overview (Lot button per line, or "Pick lots" for the whole list; 15-12: the list no longer opens by itself from the Raw tile on Active batches). Several lots per line; oldest lot first; exactly the batch amount (no over-picking for now). A lot is booked out (`stock_movements`, source `order_picking`, linked to the batch line) as soon as its amount is in; "Order picking complete" only when every line has its lots (database check). After completion a change is booked as a Correction. Lots can never go below zero (`lot_balances`). Yeast (at brewing) and cellar additions (fermentation, lagering, processing) follow later. Older batches keep their typed lot numbers. The 68 test book-outs were removed. |
| 14-12 | Book out material: every book-out has exactly one reason: Normal addition, Off-recipe, Spoilage or Correction (`stock_movements.reason`, replaces the three flags). Only Normal additions from order picking skip accounting sign-off; everything else (yeast, cellar additions, corrections, off-recipe, spoilage) needs it. Scope: ingredients; packaging materials later. |
| 15-12 | Lots for yeast and cellar additions (batches with `lots_from_stock`): the lot is chosen when the addition is done, and the tick is not saved without it. Yeast: filling in "Pitched on" (Brewing). Fermentation / lagering: the action tag that ticks off a plan step linked to the addition (Fermentation log). Processing: the tick per HBT. The amount is prefilled with the calculated amount and can be changed; several lots allowed. These book-outs (source `addition`) need accounting sign-off. Removing the tick, tag or pitch date returns the lots (Correction). "Cellar adds completed" needs lots on every cellar addition and yeast line. Batch edit rights are enough to book (Packaging has no Inventory edit rights). The Overview Lot button on these lines books a lot by hand for an addition without a tick. An "as needed" addition without an amount (Lactic Acid) also asks for its lot; the amount is typed in (15-12). |
| 16-12 | Yeast lots (chosen at "Pitched on") skip accounting sign-off, also their returns: the brewers pick yeast and zinc sulfate, and Mdrank books them with the other raw materials after brewing (Order picking → Brewing → Mdrank). The app still books yeast out of stock as soon as the lot is chosen. Cellar additions keep their sign-off. | Jaap |
| 16-12 | Order picking: brewing additions without an amount in the recipe ("as needed", e.g. zinc sulfate on most recipes) take a lot with any typed amount and do not hold up "Order picking complete". Same idea as Lactic Acid in the cellar additions (15-12). | Jaap |

## Parked (do not build yet)
- Closing the filling report (Completed / Signed) and the "Entered in Mdrank"
  fields: wait for Jaap's talk with the admin.
- Packaging materials from stock (lots of yeast, cellar additions, malt,
  hops and brewing additions are built: 14-12 and 15-12).
| 28-12 | Lots from stock on older active batches (made before 14-12, `lots_from_stock` false): an empty lot of a cellar addition, yeast or dry hop is chosen from stock, because those are still added now. Cellar additions: the tick (Fermentation log, Processing) asks the lot, with "No lot from stock" for material that was never booked in; the Overview has a "Choose lot" button. Dry hops: Overview button, booked as an addition (source `addition`, accounting sign-off; migration `addition_lots_dry_hop_older_batches`). A typed lot number stays typed. Malt, boil hops and brewing additions of those batches keep the typed field: they were used before the stock count. Nothing becomes required (no check on "Cellar adds completed" / order picking). Active = not completed and stage not closed. Rule: `lateStockLine` / `asksStockLot` in addition-lots.js. |
| 28-12 | Tag functions: what a tag does (Addition: step choice, lot, dose; Cooling: temperature; Transfer / Transport TT60 / Processing GLT: tank move; To barrels: stage) is a `special_function` on the tag, chosen in Settings › Cellar action tags, not its code. One tag per function. The behaviour itself stays in the app and database. |
| 28-12 | One Cooling tag: Cooling 0C / 12C / 16C became "Cooling" with a temperature (`fermentation_log_entry_tags.temperature_c`), asked in a popup prefilled from the next open cooling step. The tag ticks off the open cooling step of that temperature (the temperature in the step title), else the first one without a temperature ("Cooling to lagering temperature"), changeable or "No plan step". Existing by-order ticks were first pinned to their step so progress did not shift; 12C/16C were switched off, not deleted (migration `one_cooling_tag`). |
| 28-12 | "Sample to lab" became "Anton Paar sample" (tag code `anton_paar_sample`, Cellar plan part, generated step title, existing recipe and batch steps; migration `anton_paar_sample_tag`): it is the Anton Paar sample, "lab" was confused with other samples. The internal part kind / generated key `sample_lab` stays. |
| 28-12 | Nano Flavor calculator built after Jaap's Excel: shown for batches whose plan has the "Nano started" tag (function `nano_flavor`); targets from the specification; one run per batch; final alcohol does not fill the batch alcohol. |
| 29-12 | Book-out reasons in two groups: Batch addition (Normal addition, Off-recipe addition) needs a beer batch; Administrative (Spoilage, Correction, new On loan) does not, the batch is optional. Enforced by `stock_movements_batch_reason_check`. All still go to accounting sign-off. |
| 29-12 | Inventory menu: Book in material leaves the menu (open it from the Stock overview or from Ordering › Book in); Contracts becomes the third tab under Ordering; Book out material is renamed Manual booking, and Accounting sign-off is its own menu item (same page, `voorraad-uitboeken.html#accounting`, no tabs any more). |
| 31-12 | Batch creation no longer generates and downloads the Excel batch report when a batch is created (replaces the 15-10 decision). The Download button in the batch list still makes the Excel on request. |
