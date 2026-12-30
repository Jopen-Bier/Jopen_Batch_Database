# Data model — batch report

Live schema checked 19-10-2026. **Check it again before writing a migration**
(`CLAUDE.md`). All objects live in `public`. Conventions: `ARCHITECTURE.md`
§3.2. Every new table gets `created_at timestamptz default now()`,
`created_by uuid default auth.uid() references users(id)`, `updated_at`,
`updated_by` and the `set_updated_at()` trigger, unless noted — these are not
repeated below. "Operator" / "Op." / initials in the UI = `created_by`
(joined to `users.initials`); there is no separate operator column unless a
second person must be recorded.

FKs to `batches(id)` use `on delete cascade` (a batch can be deleted in
`batchcreation.html`; its report rows go with it). Other FKs: no cascade.

## Existing tables used (do not duplicate their facts)
| Table | Used for |
|---|---|
| `batches` | batch number, name, recipe, brew count, status, yeast pitching (`yeast_*`), `order_picking_date`, `glt_empty`, `lots_from_stock` (lots picked from stock; false for batches before 14-12-2026) |
| `recipes` | name, version (`version_major`/`version_minor`), `location` (`wp`/`jk`) = brewhouse, `brew_volume_hl` |
| `recipe_ingredients` | `addition_type` (malt, boil_hop, dry_hop, brewhouse_addition, cellar_addition, yeast), `quantity`, `unit`, `timing` (dry hop: `warm`, `cold_16`, `cold_2`, …), `alpha_pct`, `color_ebc`, `hop_dosing_tank`, `all_in_first_brew` |
| `recipe_specs`, `recipe_fermentation`, `recipe_brewing_specs`, `recipe_packaging`, `recipe_process_steps`, `recipe_comments` | specs and targets shown read-only on the batch screens |
| `lots`, `stock_movements` | lots per batch ingredient = consumption on the batch (`batch_id`, `batch_ingredient_id` for order picking, `reason` batch addition normal / off_recipe (needs `batch_id`) or administrative spoilage / correction / on_loan (batch optional), `source` manual / order_picking / addition, `dosing_check_id` / `log_entry_tag_id` = the Processing tick or Fermentation log tag an addition lot belongs to, accounting sign-off); view `lot_balances` = received − booked out per lot |
| `users` | `name`, `role_id`; new `initials` |
| `permission_modules`, `role_permissions` | module `batches` |

Unused, empty columns on `batches` (0 rows filled): `operator`, `extract`,
`alcohol`, `bitterness`, `color`, `ph`, `total_final_volume`, `brew_date`.
Leave them alone (see open-questions).

---

## Phase 0 — foundation

### `tanks` (new)
| Column | Type | Notes |
|---|---|---|
| id | bigint identity PK | |
| code | text unique not null | as on the floor: `CKT1`, `GLT21`, `LT51`, `HBT14` |
| tank_type | text not null | check in (`ckt`,`glt`,`lt`,`hbt`) |
| number | integer not null | sort key (tank order in Active batches) |
| location | text not null | check in (`wp`,`jk`) |
| volume_hl | numeric not null | |
| is_active | boolean not null default true | inactive: hidden in dropdowns, kept in history |

Seed (from Jaap, 15-10):
- JK: CKT1–5 60 hl, CKT6 20, CKT7 30, CKT8 10.
- WP: LT11–12 10, LT13–14 20, LT15–16 30; GLT21–22 60, LT23–24 60,
  GLT25–28 60; GLT31–35 120; GLT41–45 120; LT51–58 180; GLT61–64 320;
  HBT11–12 30, HBT13 20, HBT14–15 60, HBT16–18 120. (52 tanks.)
- Confirmed 19-10: all HBTs at WP; a CKT is a combi tank (fermentation and
  lagering).

RLS: select for every logged-in user; insert/update/delete via `settings`.
No access for `anon`.

### `users.initials` (new column)
text, nullable. Typed by hand (invite form and Users list), as used on the
floor (EVL, BS1, MVG). Unique ignoring case (`users_initials_key` on
`upper(initials)`): the 2026 Excel import links initials to users.
Changed 21-10 (migration `20261021073000_users_initials_manual`, Jaap): the
first version generated initials from the name (`set_user_initials()` /
`initials_from_name()`); these clashed with the floor initials and were
dropped.

### Permission module
`update permission_modules set name = 'Batches & batch reports' where module_key = 'batches'`.
No new module.

### `batch_audit_log` (new)
| Column | Type | Notes |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint | not an FK (row stays after the batch is deleted) |
| table_name | text not null | |
| row_id | text not null | |
| action | text not null | check in (`insert`,`update`,`delete`) |
| old_data / new_data | jsonb | |
| changed_by | uuid default auth.uid() | |
| changed_at | timestamptz default now() | |

Generic trigger function `log_batch_change()` (security definer, fixed
`search_path`), attached AFTER INSERT/UPDATE/DELETE to every new batch table
(each phase attaches its own tables). `batch_id` = `NEW/OLD.batch_id`, or via
the parent for child tables (pass the lookup as a trigger argument, or give
child tables a `batch_id` column too — preferred: every batch table has
`batch_id`). Built (phase 0): every batch table has `batch_id`; `row_id` =
the `id` column, or for a composite key the columns passed as trigger
arguments joined with `:` (`log_batch_change('entry_id', 'tag_id')`);
updates that change nothing are not logged. RLS: select
`can_view('batches')`; no insert/update/delete policies (trigger only).

### View `batch_stages` (new, `security_invoker = true`)
One row per batch: `batch_id`, `stage`, `start_date`, `end_date`, plus the
fields Active batches needs. Stage logic in business-rules.md. **Phase 0
version**: `planned` → `raw`, `completed` → `closed` (the process tables do
not exist yet); each later phase extends the view. `start_date` / `end_date`
are `date` (start = brew 1 mash-in, local date) — keep the type when the view
is replaced (`create or replace view` cannot change a column type).

---

## Phase 2 — Overview

### `batches` (new columns)
| Column | Type | Notes |
|---|---|---|
| order_picking_completed_at | timestamptz | null = not complete; set when the checkbox is ticked |
| order_picking_completed_by | uuid → users | |

### `batch_ingredients` (new) — snapshot of the recipe
| Column | Type | Notes |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null → batches | cascade |
| recipe_ingredient_id | bigint → recipe_ingredients | on delete set null; trace only (see below) |
| ingredient_id | bigint → ingredients | empty only for recipe lines without ingredient (copied with their note) |
| is_added | boolean not null default false | **true = added in this batch**; then ingredient_id is required (check) |
| addition_type | text not null | same values as `recipe_ingredients.addition_type` (+ `base_beer` in phase 8) |
| timing | text | copied |
| unit | text | copied |
| sort_order | integer | |
| recipe_quantity | numeric | frozen at snapshot; null for added rows |
| quantity | numeric | batch value (editable) |
| recipe_alpha_pct / alpha_pct | numeric | hops |
| recipe_color_ebc / color_ebc | numeric | malt |
| hop_dosing_tank | integer | copied |
| all_in_first_brew | boolean | copied |
| is_removed | boolean not null default false | soft delete: removal stays visible as a deviation |
| deviation_reason | text | required in the UI as soon as the row deviates |
| note | text | copied from the recipe line |

Built (phase 2), different from the first design: "Added" is its own column
(`is_added`), and the batch keeps its own frozen recipe values. (At the time
`recept-invoer.html` re-inserted every recipe line on save; since PR #7 lines
keep their id via `save_recipe_ingredients()`, so the trace survives a recipe
save and is only cleared when the line itself is deleted.) 51 recipe lines (19-10) have no ingredient (blend notes and
similar); they are copied with their `note`, hence `ingredient_id` nullable.

Function `snapshot_batch_ingredients(p_batch_id bigint)` — inserts from
`recipe_ingredients` of the batch's recipe **only if the batch has no rows
yet** (idempotent). Called by an AFTER INSERT trigger on `batches`, and by the
page on first open. Migration backfills all batches with status `planned`.

Lots (read-only on the Overview): `stock_movements` where `batch_id` = batch
and `movement_type = 'consumption'`, joined to `lots` (lot code) and matched
to the batch ingredient by ingredient **group** (`ingredients.ingredient_group_id`,
so another version of the same ingredient still matches). No stock movement
uses `recipe_ingredient_id` (19-10). Open: add `stock_movements.batch_ingredient_id` for
exact matching of added rows (open-questions).

---

## Ticks per brew / per HBT (22-10, migration `20261023150000_batch_dosing_checks`)
`batch_dosing_checks`: `id`, `batch_id` (cascade), `batch_ingredient_id`,
`batch_brew_id` or `batch_hbt_id` (exactly one), `checked_at`,
`checked_by`. Foreign keys over (id, batch_id) to `batch_ingredients`,
`batch_brews`, `batch_hbts` (cascade; both tables got unique (id, batch_id)
for it); unique (line, brew) and (line, HBT). RLS module "batches" (select
view, insert / delete edit, checked once per query); audit trail.

## Phase 3 — Brewing

### `batches` (new column)
`brewhouse_recipe_number` text — "Recipe number Braukon". (The brewhouse
software recipe *name* stays in `recipe_brewing_specs.brewhouse_recipe_name_wp/_jk`.)

Built (phase 3): `glt_tank_id` (→ `tanks`) is added here instead of phase 4 —
the GLT / CKT is chosen on the brew day and Active batches sorts by tank.
`batch_stages` gets extra columns `brews_planned` (= `brew_count` rounded
up), `brews_started`, `brews_ended`, `last_brew_ended_at`.

`yeast_pitched_by` is text and empty in all rows → change to uuid → users in
this phase (pitched by = chosen user, default the logged-in user).

### `batch_brews` (new) — one row per brew
| Column | Type | UI label |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null → batches | |
| brew_number | integer not null | unique (batch_id, brew_number) |
| software_order_number | text | Order no. software |
| brewer_id | uuid → users | Brewer start |
| mash_in_started_at | timestamptz | Start mashing — brew 1 sets the start date and stage Brewing |
| mash_water_hl | numeric | Mash water |
| mash_in_ph | numeric | pH after mashing-in |
| mash_acid_l | numeric | Acid correction (UI may show ml) |
| mash_corrected_ph | numeric | pH after correction |
| is_iodine_test_ok | boolean | Iodine test OK? |
| has_mash_schedule_deviation | boolean | Deviation from mash schedule? |
| mash_rinse_water_hl | numeric | Rinse water ("Spoelwater" in the Excel Mashing block, WP and JK; migration `20261021120000`, 21-10) |
| first_wort_extract | numeric | Plato first wort (°P) |
| last_runnings_extract | numeric | Extract last runnings (°P) |
| cumulative_sparge_volume_hl | numeric | WP only |
| last_runnings_ph | numeric | WP only |
| first_wort_volume_hl | numeric | First runnings — JK only |
| sparge_water_hl | numeric | JK only |
| sparge_runnings_hl | numeric | JK only |
| lauter_time_min | numeric | Filtration time |
| boil_start_ph | numeric | |
| boil_start_extract | numeric | |
| boil_start_volume_hl | numeric | Volume start boil (80 °C) |
| boil_acid_l | numeric | Acid correction (boil) |
| boil_acid_ph_note | text | pH after acid correction / time |
| boil_time_min | numeric | Total boil time |
| boil_end_extract | numeric | |
| extra_addition | text | |
| whirlpool_volume_hl | numeric | |
| whirlpool_extract | numeric | |
| whirlpool_ph | numeric | |
| whirlpool_rest_min | numeric | Actual rest time |
| aeration_ppm | numeric | |
| water_addition_hl | numeric | |
| brew_volume_hl | numeric | Volume brew |
| brewer_end_id | uuid → users | Brewer end — a brew can be finished by someone else (migration `20261021064500_batch_brews_brewer_end`, 21-10) |
| brewing_ended_at | timestamptz | End of brewing — last brew → stage Fermentation, default Time 0 |
| efficiency_accepted_at / _by / _reason | timestamptz / uuid → users / text | Brewhouse efficiency outside 70–100% checked and marked as good (Recipe analytics › Data checks); all three or none, reason required (migration `20261027090000`, 27-10) |
| process_pause | text | JK only (hh:mm) |
| is_aeration_filter_steamed | boolean | JK only |
| is_wort_line_sterilized | boolean | JK only |
| ckt_cip_program | text | JK only; check in (`lo-de`,`lo-zu-de`,`lo-de-hw`,`lo-zu-de-hw`) |
| spent_grain_bin | text | JK only |

Calculated (not stored): evaporation, volume to GLT, extract to GLT, GLT
total, total brewing time (business-rules.md).

### `batch_brew_comments` (new)
`id`, `batch_id`, `brew_number` (null = all brews), `comment_time time`,
`comment text not null`. Operator = `created_by`.

---

## Phase 4 — Fermentation log

### `batches` (new columns)
| Column | Type | Notes |
|---|---|---|
| time_zero | timestamptz | "Time 0 · last brew in tank"; empty = `brewing_ended_at` of the last brew (`batch_stages.time_zero` gives the value in use), editable |
| glt_tank_id | bigint → tanks | fermentation tank (GLT or CKT) — **built in phase 3** |
| lt_tank_id | bigint → tanks | lager tank when pushed over; null = stays in GLT |

### `cellar_action_tags` (new)
`id`, `code text unique` (e.g. `cooling`, `dryhopping`, `sample_lab`),
`label text`, `is_milestone boolean` (can tick off a plan step),
`sort_order`, `is_active`. Seed: 24h purge, Purge, Spunding, Dry warm*,
Dryhopping*, Tasting, Cooling*, Addition*, Pump start, Pump stop, Transfer,
Transport, Processing, Sample to lab*, Blending, Other (* = milestone; see
mockup `Settings.dc.html`). RLS: select all logged-in; write via `settings`.
`special_function text` (28-12, migration `cellar_action_tag_functions`):
what the tag does besides ticking off a step, one of `addition`, `cooling`,
`transfer`, `transport`, `processing_glt`, `to_barrels` (null = none), at
most one tag per function (partial unique index). Chosen in Settings ›
Cellar action tags; the app (`fnOf` on the Fermentation log) and the
database (`batch_stages`, `split_batch`, `sync_batch_cellar_step_for_line`)
look at the function, never at the code.

### `cellar_plan_parts` (new) — Settings › Cellar plan
`id`, `code text unique`, `kind` check in (`dry_warm`, `cold_dry_hop`,
`cooling_lagering`, `sample_lab`, `dry_hop_at_lagering`, `addition_timing`),
`label`, `shows_on` check in (`cellar_plan`, `processing`),
`on_addition_day boolean`, `sort_order`, `is_active`, `tag_id not null →
cellar_action_tags` (the tag of the part's step; migration
`cellar_plan_part_tags`). Fixed parts have
`code = kind`; `addition_timing` rows are the timing values of cellar
additions (`recipe_ingredients.timing` holds the code). Order = order of the
generated plan (business-rules). RLS: select all logged-in; write via
`settings`; only timing values can be inserted / deleted.

### `recipe_cellar_steps` (new)
| Column | Type | Notes |
|---|---|---|
| id | bigint identity PK | |
| recipe_id | bigint not null → recipes | cascade; copied along with a new recipe version |
| sort_order | integer not null | |
| tag_id | bigint not null → cellar_action_tags | |
| title | text not null | "Cooling to 16 °C" |
| description | text | "What": hops/amounts/instruction |
| trigger_type | text not null | check in (`extract`,`day`,`after_previous`,`temperature`) |
| trigger_value | numeric | °P / day from Time 0 / °C |
| trigger_tol | numeric | ± tolerance |
| planned_day | numeric | day from Time 0: the trigger for `day`, else indicative ("~day 3"); required for `day` |
| recipe_ingredient_ids | bigint[] not null default '{}' | linked dry hop / cellar addition lines |
| starts_lagering | boolean not null default false | true on "Cooling to [lagering temp]" |
| is_generated | boolean not null default true | false once edited by hand (regeneration leaves it alone) |
| generated_key | text | which generated step this is (unique per recipe); null for steps added by hand |

Function `generate_recipe_cellar_steps(p_recipe_id, p_reset_order default false)`
implements the rules in business-rules.md; `apply_cellar_plan_order()`
regenerates all recipes with a plan in the Settings order; `save_recipe_cellar_steps(p_recipe_id, p_steps jsonb)`
saves the editor's plan (as `save_recipe_ingredients`) and then regenerates.
Helper `tolerance_value(text)`. Backfill
for active recipes and the recipes of planned batches. RLS via `recipes`.

### `batch_cellar_steps` (new) — snapshot per batch
Same columns as `recipe_cellar_steps` minus `is_generated`/`generated_key`,
with `batch_id` instead of `recipe_id` and `recipe_cellar_step_id`
(traceability). Filled by `snapshot_batch_cellar_steps(p_batch_id)` (batch
insert trigger next to `snapshot_batch_ingredients`, backfill of planned
batches, and on opening the tab). Done-status is **derived** (business-rules);
`batch_stages` adds `time_zero`, `cellar_steps_total`, `cellar_steps_done`,
`next_cellar_step`, `lagering_started_at`.

The plan follows the batch's cellar additions (migration
`batch_cellar_steps_follow_batch_lines`, 28-12): `batch_ingredient_ids`
links a step to batch lines that are not in the recipe. The trigger
`trg_batch_ingredients_sync_cellar_steps` (→ `sync_batch_cellar_step_for_line`)
adds an "Addition · <name>" step when a cellar addition is added on the batch
or put back, and deletes its step when the line is removed, unless the step
is ticked off in the log. Processing timings get no step, as in the recipe
generator. `snapshot_batch_cellar_steps` reconciles the first copy the same
way; `reconcile_batch_cellar_steps(p_batch_id)` does it for an existing batch.
A step removed by hand for a recipe line that is still there does not come
back. Steps are also added and removed by hand on the Fermentation log
(RLS: insert = edit, delete = delete batches). `tag_log_entry_with_lots`
counts both links as the step's lines.

### `fermentation_log_entries` (new)
| Column | Type | Notes |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null → batches | |
| measured_at | timestamptz not null | Date + Time |
| extract | numeric | °P ("Plato") |
| temp_high / temp_low | numeric | °C |
| ph | numeric | |
| comment | text | |

Day (since Time 0), °P decrease and hours are calculated.

### `fermentation_log_entry_tags` (new)
`id` PK, `entry_id → fermentation_log_entries` (cascade), `tag_id →
cellar_action_tags`, `batch_id` (for RLS/audit; foreign key (entry_id,
batch_id) so it is always the batch of the entry). The same tag can be on one
entry more than once (several additions the same day; migration
`log_entry_tags_repeat`, 20-10; first version had PK (entry_id, tag_id)).
`temperature_c numeric` (28-12): the temperature of a Cooling tag.
`batch_cellar_step_id` (nullable; foreign key (batch_cellar_step_id,
batch_id) → batch_cellar_steps (id, batch_id), set null on delete): the plan
step the tag ticks off when the user chose it (migration
`log_entry_tag_step`).

### `batch_transfers` (new — created here, full flow in phase 8)
| Column | Type | Notes |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null → batches | source batch |
| from_tank_id | bigint → tanks | GLT/LT/HBT of the source batch |
| destination | text not null | check in (`batch`,`discard`) |
| to_batch_id | bigint → batches | required when destination = `batch` |
| volume_hl | numeric not null | |
| transferred_at | timestamptz not null | counts on both batches from this moment |
| reason | text | required for discard |
| comment | text | |

---

## Phase 5 — Processing

### `batches` (new columns)
| Column | Type | UI |
|---|---|---|
| cellar_additions_done | boolean not null default false | Check before processing · Cellar adds completed |
| tasting_comment | text | Comments tasting |
| tasting_result | text | check in (`go`,`no_go`) — Go / Not go |

(`glt_empty` already exists — "GLT empty?".)

### `processing_sessions` (new)
| Column | Type | UI |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null → batches | |
| session_number | integer not null | tabs |
| started_by / ended_by | uuid → users | Operator start / end |
| processing_date | date | sets stage HBT |
| start_time / end_time | time | duration calculated |
| tank_id | bigint → tanks | Processed from (G)LT |
| outlet | text | check in (`standpipe`,`bottom_valve`) |
| discharge_count | integer | Discharges |
| discharge_interval_min | numeric | Interval (min) |
| centrifuge_in_time | time | Start measurements · Centrifuge in |
| centrifuge_in_o2_ppb / centrifuge_in_co2_gl | numeric | |
| centrifuge_out_time | time | Centrifuge out |
| centrifuge_out_o2_ppb / centrifuge_out_co2_gl | numeric | |
| start_flow_hl_h | numeric | Start flow |
| start_turbidity_ebc | numeric | Start turbidity |

### `processing_comments` (new)
`id`, `batch_id`, `comment_time time`, `comment text not null`.

### `batch_hbts` (new) — one row per fill of an HBT by the batch
| Column | Type | UI |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null → batches | |
| tank_id | bigint not null → tanks | the same tank can occur twice (refill, 21-10) |
| intended_formats | text[] | values `bottle`,`can`,`keg` — Intended for |
| avg_inline_o2_ppb | numeric | Avg. in-line O2 |
| avg_pu | numeric | Avg. PU |
| avg_turbidity_ebc | numeric | Avg. turbidity |
| avg_flow_hl_h | numeric | Avg. flow |
| released_at | timestamptz | null = not released |
| released_by | uuid → users | |
| sort_order | integer | |

Built (phase 5, migration `batch_report_processing`): `processing_sessions`
has unique (batch_id, session_number); `batch_hbts` and `processing_sessions`
have unique (id, batch_id) so `hbt_readings` points at an HBT and a session of
its own batch (foreign keys over both columns; deleting a session keeps its
readings without a session); `batch_hbts` checks released_at and released_by
together. `batch_stages` adds `first_processing_date`, `hbts_total`,
`hbts_released`, `hbt_codes`, `hbt_formats`.
Changed 21-10 (migration `20261021055205_batch_hbts_refill`, Jaap): the
unique (batch_id, tank_id) is dropped, a plain index (batch_id, tank_id)
keeps the lookups fast. A tank filled, emptied and filled again over the
processing days is one row per fill, each with its own readings and end
value; `hbt_codes` then lists the tank twice.

### `hbt_readings` (new)
| Column | Type | UI |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null | |
| batch_hbt_id | bigint not null → batch_hbts | cascade |
| processing_session_id | bigint → processing_sessions | Session (an HBT can span sessions) |
| sort_order | integer not null | last row = end value |
| level_hl / o2_ppb / co2_gl | numeric | |
| co2_target | text | check in (`bottle`,`can`,`keg`) |
| comment | text | |

---

## Phase 6 — Filling

### `filling_sessions` (new)
| Column | Type | UI |
|---|---|---|
| id | bigint identity PK | |
| batch_id | bigint not null → batches | |
| session_number | integer not null | |
| filling_date | date | first filling input → stage Filling |
| batch_hbt_id | bigint → batch_hbts | HBT |
| package_format | text | check in (`bottle`,`can`,`keg`) |
| volume_hl | numeric | |
| start_time / end_time | time | |
| sampled_by | uuid → users | Sampled by (Filled by = `created_by`) |
| is_first_package_checked | boolean | First package check (two operators) |
| is_fill_tube_checked_first | boolean | Fill tube detection · first package |
| is_fill_tube_checked_end | boolean | Fill tube detection · end of batch |
| are_burst_bottles_controlled | boolean | bottle only |
| first_package_checked_by / _by_2, fill_tube_checked_first_by / _end_by, burst_bottles_controlled_by | uuid → users | initials of the checks above |
| cleaning_start_by / cleaning_end_by | uuid → users | Manual cleaning routine: can start and end, bottle end |
| is_cleaning_start_na / is_cleaning_end_na | boolean not null default false | N.A. instead of initials |
| seamer_checked_by, air_blower_checked_by | uuid → users | can, 1st packaging |
| can_pallets_checked / can_pallets_checked_by | integer / uuid → users | can: empty pallets with the 1st layer checked |
| cork_width_checked_by, rinser_checked_by | uuid → users | bottle: oPRP 4 and visual check rinser |
| line_clean_checked_by | uuid → users | keg, start production |
| is_hbt_finished | boolean not null default false | HBT finished? |

Built (migration `batch_report_filling`): unique (batch_id, session_number)
and (id, batch_id); `batch_hbt_id` is a foreign key over (batch_hbt_id,
batch_id) to `batch_hbts`, set null when the HBT is deleted.
`batch_stages` adds `first_filling_date`, `hbts_finished`,
`filled_volume_hl`.

### `filling_measurements` (new)
`id`, `batch_id`, `filling_session_id` (cascade), `measured_time time`,
`tpo_ppb`, `hso_ppb`, `do_ppb`, `headspace_volume`, `pressure_bar`,
`temp_c`, `co2_gl` (bottle/can, 20 °C), `keg_co2_gl`, `keg_o2_ppb`,
`comment` (24-12, `20261224100000_filling_measurement_comment`).
Foreign key (filling_session_id, batch_id) → filling_sessions (cascade).

---

## Phase 7 — Filling report
Master data (RLS: select all logged-in, write via `settings`):
- `packaging_articles`: `id`, `code` unique, `name`, `package_format`,
  `liters_per_unit`, `ean`, `mdrank_article_number`, `is_active`.
- `packaging_materials`: `id`, `code` unique, `name`, `unit`,
  `mdrank_article_number`, `is_active`.
- `packaging_article_materials` (BOM): `article_id`, `material_id`,
  `quantity` (per article). Box 24x33 = with labels, BLANCO = without.

Per filling session:
- `filling_session_articles`: `id`, `batch_id`, `filling_session_id`,
  `article_id`, `quantity`, `comment`.
- `filling_session_materials`: `id`, `batch_id`, `filling_session_id`,
  `material_id`, `quantity` (used, booked out), `comment`.
- `comment` (22-10, `20261022090000_keg_collar_other_keg`): which keg a
  "20L other keg" row was (Warsteiner, Florijn, Global Keg). The filling
  report shows the field on other-keg rows and on any row with a comment.
  Same migration: material `keg_collar` (Fustkraag, no BOM) and
  `other_keg_20` as article (keg, 20 l) and material (BOM: keg + keg cap).

Built 20-10 (migration `20261020150212_batch_report_filling_report`):
- Master data also has `sort_order` and the created_/updated_ columns;
  `code` is snake_case and unique; `packaging_materials.unit` default `pcs`;
  `packaging_articles.package_format` bottle / can / keg,
  `liters_per_unit > 0`. BOM: own `id`, unique (article_id, material_id),
  `quantity > 0`; deleting an article removes its BOM, a material in a BOM
  or booked cannot be deleted (no cascade).
- Session articles / materials: unique per (session, article / material),
  `quantity >= 0` and may be empty while being entered; foreign key
  (filling_session_id, batch_id) → filling_sessions (cascade); the article /
  material itself cannot be deleted while booked.
- Seed: the 18 articles, 32 materials and 58 BOM lines of the mockup
  (Jaap checks / completes them in Settings › Packaging articles /
  materials).
- Cleanup after the rooktest (Jaap, 20-10, migration
  `20261020143543_packaging_cleanup`): neck labels (33cl, 75cl) are no
  longer used and the Global Keg is not filled — removed, leaving 17
  articles, 29 materials, 53 BOM lines.
- No new `batch_stages` columns: the balance is computed in the page.
- Package format **tank** (Jaap, 21-10, migration `20261021160000`): tank
  beer for the Jopenkerk, processed into the transport tank **TT60** (an
  inactive tank of type hbt, so it is a fill in the history but not offered
  in dropdowns) and booked as article `tank_jopenkerk` (100 l per unit, no
  materials). Counts as packaged; measured like a keg (CO2 / O2, keg spec).
  The format checks on `packaging_articles`, `filling_sessions`,
  `batch_hbts.intended_formats` and `hbt_readings.co2_target` include it.
- **Transport tank** (Jaap, 11-12-2026, migration `20261212100000_transport_tank`):
  `tanks.transport_article_id` (FK packaging_articles) marks a transport
  tank and names the article it is booked as. TT60 (own tank, now active,
  article `tank_jopenkerk`) and **TTxx** (external tank, 240 hl, article
  `tank_external` "Tank beer external (TTxx)", no Mdrank number yet). On
  Processing it is its own choice next to the HBTs (a `batch_hbts` row,
  `intended_formats` `{tank}`, same readings and Release); "Tank" is no
  longer offered as "Intended for" on a normal HBT. `sync_transport_filling()`
  (SECURITY DEFINER, called by triggers on `hbt_readings`, `batch_hbts` and
  `processing_sessions.processing_date`) keeps one filling session per fill:
  package tank, volume = end value, date = processing date of the end
  reading's session, HBT finished; plus one `filling_session_articles` line
  (the tank's article, count = hl × 100 / litres per unit). No end value or
  the fill deleted → the session is removed. Filling and Filling report show
  it read-only.

Documents (Jaap, 21-10; migration `20261021061848_batch_documents`):
`batch_documents`: `id`, `batch_id` (cascade), `document_type`
(`production_order` | `filling_order` | `filling_report` | `other`),
`file_name`, `storage_path` (unique), `size_bytes`, `uploaded_by`,
`uploaded_at`; partial unique index (batch_id, document_type) where the type
is not `other`: one file per type (replacing updates the row), any number of
Other documents. RLS
module "batches", audit trail. Files in the private storage bucket
`batch-documents` (path `<batch_id>/<type>/<time>_<name>`; storage select
`can_view`, insert / delete `can_edit('batches')`: replacing removes the old
file). Deleting a batch removes the rows, not the files. `batch_stages`
appends `documents_uploaded` (of the three types) and `other_documents`.

Parked columns on `batches` (do not create until Jaap decides):
`filling_comment`, `mdrank_entered_by`, `mdrank_entered_at`,
`filling_report_completed_by/_at`, `filling_report_signed_by/_at`.

---

## Phase 8 — Splits
`batch_transfers` exists (phase 4). Adds: base beer in recipes and batches
(`addition_type = 'base_beer'`), "new batch from split" (next sequential
batch number, brew count 0). How a base beer line references the source beer
is open (open-questions).

Built 20-10 (migration `20261020151500_batch_report_splits`):
- `recipe_ingredients.source_recipe_group_id uuid` and the same on
  `batch_ingredients` (snapshot copies it); `addition_type` allows
  `base_beer`; check: base_beer ⇔ source_recipe_group_id set, and on recipe
  lines no ingredient and 0 < quantity ≤ 100 (%). No foreign key:
  `recipes.recipe_group_id` is shared by the versions.
- `save_recipe_ingredients()` saves `source_recipe_group_id`.
- `split_batch(p_batch_id, p_transferred_at, p_volume_hl, p_from_tank_id,
  p_destination 'new'|'batch'|'discard', p_recipe_id, p_to_batch_id,
  p_reason, p_comment)` → `{ transfer_id, to_batch_id, batch_number,
  log_entry_id }`; security invoker, execute for authenticated only.
- `batch_stages` appends `incoming_volume_hl`, `first_incoming_at`; a batch
  without started brews that received beer is brewed (fermentation /
  lagering) and gets its start date and Time 0 from the first transfer.
- No new table: `batch_transfers` (phase 4) holds both directions.

---

## Lifecycle after the 2026 import (23-10, `20261023090000_batch_lifecycle`)
- `batch_transfers.empties_tank` boolean not null default false: "Tank empty:
  this was the whole batch" (Split popup and the transfers table). The
  source batch counts as Filled (`batch_stages.emptied_at`).
- `batches.filling_report_checked_at` / `_by`, `mdrank_processed_at` / `_by`:
  the two checks at the bottom of the Filling report; both = Closed.
- `batches.lagering_started_at`: "Start lagering now" by hand.
- The tag with function `to_barrels` ("To barrels"): stage `barrel`. The
  first tag with function `cooling` starts lagering.
- `batch_tank_moves` (new): `id`, `batch_id`, `entry_tag_id` (unique, the
  "Transfer" tag on a log entry, cascade), `from_tank_id`, `to_tank_id`,
  `volume_hl`, `o2_ppb`, `co2_gl`, created_/updated_. RLS on `batches`.
- `batch_stages` appends `emptied_at`, `on_barrels`,
  `filling_report_checked_at`, `mdrank_processed_at`; `end_date` = the later
  check; rules in `business-rules.md`.

## Lot numbers by hand (23-10, `20261023130000_batch_ingredient_lot_number`)
- `batch_ingredients.lot_number` text: typed per ingredient on the Overview,
  as in the Excel report. The stock link (`lots`, `stock_movements`) comes
  later; a lot booked out in stock only shows as the placeholder.

## RLS summary
| Tables | select | insert / update | delete |
|---|---|---|---|
| all batch tables above (`batch_*`, `fermentation_*`, `processing_*`, `hbt_readings`, `filling_*`) | `can_view('batches')` | `can_edit('batches')` | `can_delete('batches')` |
| `batch_audit_log` | `can_view('batches')` | trigger only | none |
| `tanks`, `cellar_action_tags` | every logged-in user | `can_edit('settings')` | `can_delete('settings')` |
| `packaging_*` | every logged-in user | `can_edit('packaging')` | `can_delete('packaging')` |
| `recipe_cellar_steps` | `can_view('recipes')` | `can_edit('recipes')` | `can_delete('recipes')` |

Split `FOR ALL` into separate insert/update/delete policies (advisor fix of
18-10). DELETE must be allowed wherever EDIT is, per role.

### `batch_nano_runs` / `batch_nano_readings` (28-12, migration `nano_flavor_runs`)
Nano Flavor de-alcoholisation. `batch_nano_runs`: one per batch (`batch_id`
unique): `initial_extract` (°P), `initial_volume_hl`, `target_extract` (°P),
`target_alcohol` (%), `ogw_added_hl` (OGW added so far), `permeate_flow_hl_h`.
`batch_nano_readings`: `batch_id`, `measured_at`, `ogw_added_hl`,
`alcohol_pct` (Anton Paar). Both with created/updated by/at, RLS as the other
batch tables (`can_view`/`can_edit('batches')`), audit via `log_batch_change()`.
Tag function `nano_flavor` (on "Nano started") decides which batches get it.
