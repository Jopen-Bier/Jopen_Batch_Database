# Architecture — Jopen Batch Database

The map of this system. Read it before adding a page, a table or a new app on
the same database. The hard rules are summarised in `CLAUDE.md`.

> **State (18 Oct 2026).** The database is fully English: every table,
> column, view, function and value code (renamed in four steps — core,
> inventory, recipe, production — per `supabase/rename-map.json`). Older
> page code is still partly Dutch and reaches the database through the
> translation layer (§6a); pages are translated one by one when they are
> substantially reworked (§7). Everything **new** follows the conventions
> below; the Guard workflow (§6) checks the naming of new migrations.

---

## 1. What it is

A brewery management web app for Jopen (≈15 users), replacing the Excel/VBA
workflow around `Moederdata.xlsm`: recipes, ingredients, product sheets,
brew planning, consumption forecast, inventory (lots + ledger), batch
creation with Excel batch-report generation, users and roles.

| Layer | Technology |
|---|---|
| Frontend | Plain HTML + vanilla JS, one file per page, no build step. Hosted on GitHub Pages from this repo. |
| Backend | Supabase (Postgres 17, eu-central-1): Auth, RLS, Edge Functions, Storage. |
| Excel output | `xlsx-direct.js` (JSZip + raw XML patching). ExcelJS only for simple new exports, never to load/save existing templates. |
| Automation | GitHub Actions: guard on every push, nightly backup + restore check, weekly restore test, nightly schema snapshot. |

UI language: **English**. Database names and new code: **English**
(older code is still partly Dutch — see §7).

---

## 2. Repository layout

```
*.html                     one page per screen (see §4)
config.js                  Supabase client + auth helpers — loaded on EVERY page
nav.js                     navigation, login guard, permission helpers — EVERY page
jopen-shared.css           shared styles
jopen-utils.js             shared generic helpers (escapeHtml, fetchAllRows, …)
db-legacy-names.js         translation layer for not-yet-translated pages (generated; §6a)
water-salts.js             water-salts calculation (shared module, has a test)
brew-calculations.js       hop utilization, EBU, malt color (shared module, has a test)
product-sheets.js          product-sheet validity light; the oldest active product sheet decides (ingredients + QA overview, has a test)
allergens.js               the 14 EU allergens + cross-contamination per ingredient (ingredients.cross_contact_allergens: status, text, validation; ingredients + QA overview, has a test); vitalActionLimit() from Settings › VITAL calculation
recipe-vital.js            VITAL cross-contamination per recipe: kg raw material per litre × supplier max vs action limit, base beers by share, inputs fingerprint for the QA check (recipe_vital_checks); vitalLoad() for the QA list, the recipe flag and the product sheet ("May contain: …" in the allergen text above the action limit, warning when the QA check is missing or out of date) (has a test)
recipe-values.js           recipe value lists (codes -> labels, colours, report text; has a test)
beer-color.js              beer color scale SRM 2-40 (recipe editor + tastings)
tasting.js, tasting.css    tasting pages: scales, aroma tree, result calculations, texts (has a test)
tasting-reports.js         tasting reports: combine HBTs, score points, search (has a test)
edit-lock.js               edit lock: one person edits a recipe / ingredient at a time (table edit_locks; has a test)
report-comments.js         recipe comments -> Brew Sheet comment rows of the Excel batch report (has a test)
pallet-labels.js           printable pallet labels from the Filling page (has a test)
dosed-amounts.js           what was actually dosed of a cellar addition, for the Overview (has a test)
batch-stages.js            batch stages + list logic of the batch-report pages (has a test)
batch-ingredients.js       ingredient snapshot per batch: batch amounts, deviations (has a test)
batch-brews.js             brew log rows and calculations (evaporation, GLT volume/extract; has a test)
fermentation-log.js        fermentation log: days, gap days, cellar plan progress, ADF/ABV, calculators (has a test)
recipe-cellar-plan.js      cellar plan block of the recipe editor (recipe_cellar_steps)
processing.js              Processing tab: duration, HBT end value, CO2/O2/PU status, maturation, cellar loss (has a test)
batch-report-cards.js      shared batch-tab cards: splits / transfers (+ incoming beer, Split / transfer popup via split_batch()), cellar calculators, insertBatchRow
splits.js                  Split / transfer popup: next batch number, log text, tank after transfer, base beer check (has a test)
recipe-base-beer.js        Base beer block of the recipe editor (source beer by recipe group, share %)
filling.js                 Filling tab: spec limits, Cpk / process capability, HBT filling status, day number (has a test)
filling-checks.js          Operator checks per package type (can, bottle, keg) for the Filling tab and the Filling overview (has a test)
dosing-checks.js           tick boxes for additions per brew / per HBT: which brews apply, tick, progress (has a test)
filling-report.js          Filling report tab: book in / out per session (BOM expected, loss), volume balance, pie chart (has a test)
lot-coa.js                 CoA of a book-in: upload (replaces the old one) / open; shared by Book in material and Intake control (has a test)
lab.js                     Lab module: judge() = the verdict of lab_judge() in the database (in spec / warning past CL / out of spec past TL), limits text, "far outside" check, instruments from the parameters, status by tank, FTR share (has a test)
lab-micro.js               Lab › Microbiology: plate numbers ((round - 1) × 6 + position, FC n), cfu/100 ml from the count (= trigger lab_results_colony_count()), the micro queue, round state (incubating / to read / complete), day sheet rows (has a test)
lab.css                    Shared styles of lab.html, lab-micro.html, lab-charts.html and batch-quality.html (tables, verdict chips, buttons, dialogs)
lab-release.js             Lab release / block of an HBT: state from the newest lab_hbt_decisions row (released / blocked; withdrawn or none = waiting; released_at without a decision = released on Processing before step 9), what Lab should check per HBT (values out of spec, physical and micro apart, pending), labels (has a test)
lab-report.js              Lab reporting: FTR per sample (share of judged values within TL, taste left out, as the control charts workbook) and per ISO week (total / HBT / filling = end product), off-spec list, control chart figures (mean, SD, Cpk against TL), verdict counts, axis ticks (has a test)
lab-micro-trends.js        Micro trends: failure per sample on beer spoilers (NBB-A, RR bacteria) and hygiene (WLN, WLD bacteria) by the spec bible verdicts, failure rate per week or month with a 4-period average, last 4 weeks against the 4 before, place (can / bottle / keg line, HBT, cellar, processing) as the micro workbook's Dashboard (has a test)
lab-import.js              Lab › Excel import: the Metingen sheet of the control charts workbook → lab_samples + lab_results (only batches in JERP, with the Excel limits; saved via lab_import_samples(), skips rows already in by import_ref), and the micro workbook's Metingen sheet (microToSamples(): cfu/100 ml per agar, no limits: lab_results_prepare() judges imported micro against the spec bible; imported micro samples count as read, never in the plating queue) (has tests)
lab-spec-admin.js          Settings › Quality Assurance › Spec bible, laid out like the Excel sheets: per stage a sheet with its document history (lab_spec_versions), plus a Fermentation sheet that is shown but not judged (lab samples have no fermentation stage), sections Process / Physical-chemical / Yeast quality / Microbiological / Organoleptical, a parameter once with its bands, TL / CL / target in the Excel colours, Recorded in; edit / add / delete in a dialog; change log (has a test)
qa-intake.js               QA intake control: rows, states, search, sort, ISO-week groups (has a test)
qa-best-before.js          QA › THT: lots with stock past or within 7 days of their best-before date, QA decisions (lot_best_before_reviews), extension checks (has a test)
purchase-orders.js         Ordering materials: order number suggestion (yymmdd + initials + nn), order email NL/EN + mailto link, status labels, filter / sort of Ordered materials (has a test)
filling-overview.js        Filling overview: one row per filling session from the articles booked in, package-size columns (variants grouped), product (session, else recipe default), client, best before, checks, ISO weeks, totals (has a test)
products.js                Products on the filling session: EAN check digit, best-before months per package, recipe default product, client and best before following product / package / date (has a test)
products-tab.js            Products & EAN tab of Packaged goods (packaging.html#products): list, filters, editor with EAN check and recipe defaults (browser only)
recipe-losses.js           Recipe analytics › Losses: loss per closed batch from view batch_volume_balance, data checks, pooled loss per recipe, groupByRecipe() (has a test)
brewhouse-efficiency.js    Recipe analytics › Brewhouse efficiency: wort extract vs malt potential per brew, brewhouse sugar taken out, steps Filtration / Boil / Whirlpool, data checks (has a test)
batch-report-shell.js      shared frame of the batch tabs: header, tabs, autosave, confirm dialog, undo toast
batch-report.css           shared styles of the batch-report screens (load after jopen-shared.css)
voorraad-forecast.js       consumption calculation (shared module)
order-picking.js           order picking with lots: lines, states, lot choice, book-out reasons, sign-off rule (has a test)
addition-lots.js           lots of yeast and cellar additions chosen when ticked: proposal, checks, lot popup (has a test)
stock-units.js             stock unit per ingredient (ingredients.stock_unit): g/kg, ml/l conversion for stock lines and minimums (has a test)
productsheet-*.js          product-sheet generation (browser)
batchrapport-vullen.js     batch report generation (browser)
batchrapport-generator/    Node version of the batch report generator + template
productsheet-generator/    Node test harness for product sheets
batchrapport_cel_mapping.csv  Excel cell ↔ database field mapping for the batch report
supabase/
  migrations/              every schema change, in order (see §5.4)
  rename-map.json          agreed Dutch → English names (transition source of truth)
  functions/               Edge Functions (generate-invite-link, delete-user, auth-email, claude-reader-mcp = read-only connector for the company Claude, incl. `read_document` for files listed in `ingredient_documents` / `batch_documents` (helpers in `documents.mjs`, deploy both files); _shared/ = Graph mail + e-mail templates, see §6b)
docs/batch-report/         brief for the digital batch report (decisions, data model, rules, screens, phases, mockup)
tests/                     Node tests for shared modules (run by the Guard workflow)
tools/                     translation-layer scripts + ci_guard.py (see tools/README.md)
.github/workflows/         guard, backup, restore test, schema snapshot
.github/backup/            backup/restore scripts + RESTORE.md
```

### Script order on every page
```html
<script src="https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.117.2"></script>
<script src="config.js"></script>
<script src="jopen-utils.js"></script>
<script src="nav.js"></script>
<!-- then page-specific shared modules, then the page's own <script> -->
```

---

## 3. Database

### 3.1 Schemas

| Schema | Contains |
|---|---|
| `public` | **The brewery app** and the shared master data: users, roles, permissions, units, document types, ingredients, inventory, recipes, product sheets, planning, batches. |
| `sensory` | **Sensory** (tasting, §4a): programs, tests, samples, ratings, taste profiles, aroma list. |
| `qa`, `kpi`, … | **Separate apps** on the same database (future). One schema per app. |

Why the brewery app stays in one schema: its domains are tightly linked
(batch → recipe → ingredients → lots → users) and the Supabase Data API
(PostgREST) only embeds related tables **within the schema of the query**.
Splitting the brewery app over schemas would break those joins. The real
gain of schemas is separating *apps*, so that is where they are used.

Domains inside `public` are recognisable by table name (`recipe_*`,
`ingredient_*`, `brew_planning_*`, …) and by the grouping in §4 and
`supabase/rename-map.json`.

Rules for a new app schema:
- It owns its own tables; it never puts tables in `public` or in another
  app's schema.
- It references shared data in `public` by foreign key (users, ingredients,
  recipes, batches, …) — never copies it.
- When it needs shared data in a single query (embedding), it defines
  **explicit read views in its own schema** (e.g. `qa.users` as
  `select id, name from public.users`). That list of views is the app's
  documented dependency on the brewery app.
- Add the schema under Supabase → Project Settings → Data API →
  *Exposed schemas* and grant it (`grant usage on schema x to authenticated`
  + table grants), otherwise the frontend cannot reach it.
- Frontend access: `supabaseClient.schema('qa').from('actions')`.
- The backup picks up new schemas automatically
  (`.github/backup/eigen_schemas.sql` uses an exclusion list).

### 3.2 Naming conventions

| What | Convention | Example |
|---|---|---|
| Language | English, `snake_case`, US spelling | `color`, `utilization` |
| Main table | plural noun | `recipes`, `lots` |
| Child table | parent singular as prefix | `recipe_water`, `ingredient_documents` |
| Primary key | `id` | |
| Foreign key | `<entity>_id` | `recipe_id`, `lot_id` |
| Timestamps | `created_at`, `updated_at` (`timestamptz`) | |
| Who | `created_by`, `updated_by` → `public.users(id)` | |
| Booleans | `is_` / `has_` where it reads naturally | `is_active`, `is_removed` |
| Units in name | suffix | `_pct`, `_hl`, `_kg`, `_min`, `_g` |
| Tolerances | `_tol` suffix next to the value column | `ph`, `ph_tol` |
| Version snapshots | table suffix `_revisions` | `recipe_revisions` |
| Change logs | table suffix `_history` | `brew_planning_history` |
| Status / type values | lowercase English codes, label in the UI | `planned`, `consumption`, `wp` |
| Abbreviations | keep plant abbreviations, lowercase | `hbt`, `glt`, `ckt`, `wp`, `jk` |

Never two columns that mean the same thing (e.g. `created_at` next to
`aangemaakt_op`, or the same field in two tables). One field, one home.

### 3.3 Glossary (Dutch → English)

Use these terms in table names, column names, code and UI labels.

| Domain | Dutch | English |
|---|---|---|
| Brewing | brouwsel | brew (`brew_count` = aantal brouwsels) |
| Brewing | brouwhuis | brewhouse |
| Brewing | maischen / beslag | mash |
| Brewing | inmaischen / uitmaischen | mash in / mash out |
| Brewing | maischrust (verhogen 1–4) | mash step 1–4 |
| Brewing | spoelen / spoelwater | sparge / sparge water |
| Brewing | eerste afloop | first wort |
| Brewing | filtreren (maischfilter) | lauter (mash filter) |
| Brewing | koken / verdamping | boil / evaporation |
| Brewing | stamwort | original gravity (°P) |
| Brewing | origineel extract / restextract | original extract / final extract |
| Brewing | wortvoorkoeler | wort pre-cooler |
| Brewing | walsenmolen | roller mill |
| Brewing | beluchting | aeration |
| Ingredients | grondstof / ingrediënt | ingredient |
| Ingredients | hoofdmout | malt |
| Ingredients | hopgift (kook) | boil hop |
| Ingredients | toegift brouwerij / kelder | brewhouse / cellar addition |
| Ingredients | gist / giststam / enten | yeast / yeast strain / pitch |
| Ingredients | HDT | hop dosing tank |
| Ingredients | houdbaarheid / THT | shelf life / best before |
| Inventory | voorraad / voorraadmutatie | stock / stock movement |
| Inventory | ontvangst / uitboeking | receipt / consumption |
| Inventory | ontvangstcontrole / ingangscontrole | receiving check / incoming inspection |
| Inventory | lot / lotcode / leverancier | lot / lot code / supplier |
| Cellar | vergisting / gistkaart | fermentation / fermentation log |
| Cellar | lageren | lagering |
| Cellar | kelder | cellar |
| Cellar | splitsing / overdracht / mengen | split / transfer / blend |
| Cellar | troebeling | turbidity |
| Cellar | GLT / LT / CKT / HBT (tanks) | `glt` / `lt` / `ckt` / `hbt` (plant abbreviations; HBT = helderbiertank, bright beer tank) |
| Cellar | Time 0 (laatste brouwsel in tank) | time zero (`time_zero`) |
| Cellar | kelderplan / actietag | cellar plan / action tag |
| Batch report | afwijking (van recept) | deviation |
| Processing | verwerking | processing |
| Filling | afvullen / afvulverslag | filling / filling report |
| Filling | fles / blik / fust | bottle / can / keg |
| Filling | vat (hout) | barrel (not VAT) |
| General | paraaf | initials |
| General | revisie / historie | revision / history |
| General | tolerantie | tolerance (`_tol`) |

Agreed table and column names per table: `supabase/rename-map.json`.

### 3.4 Permissions (RLS)

- Every table has RLS on. Policies call the helper functions
  `can_view(module)`, `can_edit(module)`, `can_delete(module)`, which read
  `role_permissions` for the role of the current user (`current_role_id()`).
  `is_admin()` = active user whose role is named `admin`; admins may do
  everything.
- A **permission module** (`permission_modules.module_key`) groups tables that
  belong to one screen/function, e.g. `recipes`, `ingredients`, `inventory`.
  Roles get view/edit/delete per module in the role matrix (`rollen.html`).
- **DELETE must be allowed wherever EDIT is**, per role. A mismatch makes
  deletes silently do nothing (Supabase reports success, 0 rows).
- Reference tables that feed dropdowns everywhere (units, categories, …):
  read open to all logged-in users, write via the matrix.
- Frontend: `getCurrentUser()` (in `config.js`) returns
  `{ id, name, roleId, roleName, isActive, isAdmin }`;
  `magBekijkenModule / magBewerkenModule / magVerwijderenModule` (in `nav.js`)
  hide or disable controls. The UI is a convenience; RLS is the real guard.
- Users, user roles and the status page are admin-only (`isAdmin`).
- Policies call the helpers wrapped as `(select can_view('module'))` so the
  check runs once per query, not per row (23-10: `batch_stages` 630 → 27 ms
  for a normal user). Write new policies the same way.
- Deleting a **whole batch** is its own right: module `batch_deletion`
  ("Delete batches", one tick in the role matrix; admin only by default).
  `batches` DELETE uses it; rows inside a batch report stay on `batches`.

---

## 4. Pages

| Page | Permission module | Main tables / views |
|---|---|---|
| `index.html` | — (tiles from `JOPEN_MODULE_GROEPEN` in `nav.js`, same as the menu bar) | |
| `login.html`, `accept-invite.html`, `mfa.html` | — | auth only (`mfa.html`: two-factor set-up and code, see `docs/security/mfa.md`) |
| `recept-invoer.html` | recipes | recipes, recipe_* (brewing_specs, fermentation, water, ingredients, costs, process_steps, specs, packaging, comments, revisions), ingredients, units, water_settings, breweries. Ingredient lines are saved with `save_recipe_ingredients()` (one transaction; existing lines keep their id); the cellar plan (`recipe_cellar_steps`, via `recipe-cellar-plan.js`) with `save_recipe_cellar_steps()`, which regenerates it; base beer lines (`addition_type = base_beer`, `recipe-base-beer.js`) go with the ingredient lines |
| `receptoverzicht.html` | recipes | recipes, recipe_*, breweries, recipe_cellar_steps, cellar_action_tags, cellar_plan_parts, product_sheet_status (view), batches; cross-contamination flag via `recipe-vital.js` (recipe_ingredients, ingredients, vital_settings, vital_reference_doses, recipe_vital_checks) |
| `ingredienten.html` | ingredients | ingredients, ingredient_categories, ingredient_documents, ingredient_revisions, ingredient_declarations, ingredient_usage_counts (view), document_types, recipe_ingredients, units, suppliers (dropdowns Supplier #1–#3); a CoA with `lot_id` shows its lot code |
| `productsheet.html`, `productsheet-invoer.html` | product_sheets | product_sheets, product_sheet_revisions, product_sheet_status (view), recipes; cross-contamination outcome via `recipe-vital.js` (the allergen text is compared with the stored snapshot, as the VITAL outcome is not in `product_sheet_relevant_hash()`) |
| `brouwplanning.html` | brewing_planning | brew_planning, brew_planning_splits, brew_capacity, brew_planning_history_detailed (view), recipes, users |
| `verbruiksprognose.html` | brewing_planning (via menu) | ingredients, brew_planning, recipe_ingredients (via `voorraad-forecast.js`) |
| `batchcreation.html` | batches; delete: batch_deletion | batches, recipes, recipe_fermentation (+ batch report via `batchrapport-vullen.js`); delete via `batch-delete.js` |
| `all-batches.html` | batches; delete: batch_deletion | batches, recipes, batch_stages (view); delete a whole batch via `batch-delete.js` (+ storage bucket `batch-documents`) |
| `filling-overview.html` | batches (view) | filling_sessions, filling_session_articles, batches, recipes, breweries, packaging_articles, users, batch_hbts, tanks, products, recipe_default_products; read-only, per ISO week; Excel export (via `filling-overview.js`) |
| `active-batches.html` | batches | batches, recipes, tanks, batch_stages (view); open lab_requests: a "Lab requests N" button per section (where the batch is now, red when overdue), a LAB badge on the card, and "Sample taken" (batches or lab edit) through `lab_request_taken()`, which registers the sample with empty results for Lab's Result entry; lab_hbt_decisions: a ⛔ BLOCKED badge on a batch with an HBT blocked by Lab |
| `batch-filling-report.html` | batches | batches, filling_sessions, filling_session_articles, filling_session_materials, packaging_articles/_materials/_article_materials, batch_hbts, hbt_readings, batch_transfers, batch_brews, tanks, incoming batch_transfers, `split_batch()` (Split / transfer popup), recipes, recipe_ingredients / batch_ingredients of the receiving batch (documents: Documentation tab) |
| `batch-documentation.html` | batches | batch_documents + storage bucket `batch-documents` (Production order, Filling order, Filling report: one file each; Other: any number). All three uploaded = batch Closed (view `batch_stages`) |
| `batch-filling.html` | batches | batches, filling_sessions, filling_measurements, batch_hbts, hbt_readings, tanks, users, recipe_packaging/_fermentation; lab_hbt_decisions: a blocked HBT shows a banner and cannot be chosen for a session (trigger `filling_sessions_block_check()` refuses it too) |
| `batch-processing.html` | batches | batches, processing_sessions, processing_comments, batch_hbts, hbt_readings, batch_transfers, batch_brews, batch_ingredients, tanks, users, cellar_plan_parts, recipe_fermentation/_packaging/_process_steps, incoming batch_transfers, `split_batch()` (Split / transfer popup), recipes, recipe_ingredients / batch_ingredients of the receiving batch, batch_dosing_checks, `report_recipients()` (Email report); Release per HBT shows Lab's decision read-only (lab_hbt_decisions, `lab-release.js`; links to the Quality tab): `batch_hbts.released_at` / `released_by` follow Lab's release and the trigger `batch_hbts_release_guard()` refuses them from anywhere else; a tank with `tanks.transport_article_id` is a transport tank (TT60, TTxx): its filling session and filling report line are made by the trigger function `sync_transport_filling()` and shown read-only on Filling / Filling report; on a batch from stock the tick of a cellar addition asks for the lot (`tick_addition_with_lots` / `untick_addition_with_lots`, `addition-lots.js`), stock_movements, lot_balances |
| `batch-fermentation.html` | batches | batches, batch_cellar_steps (`snapshot_batch_cellar_steps()`), fermentation_log_entries, fermentation_log_entry_tags, cellar_action_tags, batch_tank_moves, batch_transfers, batch_brews, batch_ingredients, tanks, users, recipe_specs/_fermentation, incoming batch_transfers, `split_batch()` (Split / transfer popup), recipes, recipe_ingredients / batch_ingredients of the receiving batch; on a batch from stock an action tag on a step with a cellar addition asks for the lot (`tag_log_entry_with_lots` / `untag_log_entry_with_lots`), stock_movements, lot_balances |
| `batch-brewing.html` | batches | batches, batch_brews, batch_brew_comments, batch_ingredients, tanks, users, recipe_brewing_specs/_specs/_fermentation/_comments, batch_dosing_checks; on a batch from stock "Pitched on" asks for the yeast lot (`set_yeast_pitched_with_lots`), stock_movements, lot_balances |
| `batch-overview.html` | batches | batches, batch_ingredients, `snapshot_batch_ingredients()`, recipes + recipe_specs/_fermentation/_brewing_specs/_packaging/_water/_revisions, ingredients, stock_movements, lots, `lot_balances`; order picking popup (`order-picking.js`, picking needs Batches + Inventory edit rights; `#picking` opens the list) |
| `voorraad-overzicht/inboeken/uitboeken.html` | inventory | Menu (29-12-2026): Stock overview (book-in opens from there and from Ordering, no own menu item); `voorraad-uitboeken.html` is two menu items, Manual booking and Accounting sign-off (`#accounting`). lots (supplier mandatory on book-in, order_date, order_number), stock_movements (Book out: one required reason; Accounting sign-off skips normal order-picking book-outs), ingredients, suppliers, batches, users, contract_line_status (Contract column; book-in preview via `pick_contract_line()`); Stock overview › lot › Edit booking / Delete booking (unit locked once booked out; delete only without book-outs; the trigger re-picks the contract line when supplier, ingredient or order date change); Book in: optional CoA (`lot-coa.js`); `lots.qa_*` only via `qa_review_lot()` (guard trigger) |
| `order-materials.html` | inventory (edit) | one order at one supplier: purchase_orders + purchase_order_lines (ingredient, quantity, unit); order number typed, grey suggestion yymmdd + initials + order of the day (not unique); "Order (Dutch / English email)" saves and opens a mailto email (text from order_email_templates per language, editable with "Edit email"; built-in default in `purchase-orders.js`), "Order without email" only saves (webshop; `email_language` null); the email goes to `supplier_order_contact()` (the Orders contact, `contacts.is_order_contact`, else the main contact; SECURITY DEFINER because inventory editors may not read contacts) | · menu item "Ordering": this page and `ordered-materials.html` share the title and `.jopen-tabs` links (nav item `pages` marks both active)
| `ordered-materials.html` | inventory | orders from view purchase_order_status (status computed: in_order / partly_delivered / delivered / cancelled) and lines from purchase_order_line_status (booked / state open / partial / done); lots per line; Book in → `voorraad-inboeken.html?order_line=<id>` (prefilled, lot gets `purchase_order_line_id`); Close / Reopen line (`closed_at`); Edit: details, lines (no removal once booked in), Cancel (reason; blocked by trigger once anything is booked in) / Reopen, Email again; `?order=<id>` opens an order |
| `stock-bookings.html` | inventory | read only: every book-in (`lots`) and book-out (`stock_movements`, consumption) newest first, two tabs (Booked out / Booked in), search + period; rows from `stock-bookings.js` (tested); accounting state via `needsSignOff`; opened from the Stock overview ("All bookings"); `?tab=in` opens the book-ins |
| `contracts.html` | inventory | third tab under Ordering (menu item Ordering); two views: By supplier, and Overview (`#overview`: ingredient × supplier per start year, open / contracted, totals and value); contracts + contract_lines (per supplier; amount, unit, price), contract_line_status (view: booked / open, computed), lots (book-ins per line; `lots.contract_line_id` set on insert by trigger `lots_pick_contract_line`: oldest started line of that supplier + ingredient with an open amount, else the newest), suppliers, ingredients |
| `analytics.html` | analytics (view for every role) | Quality Assurance: sub-tabs Intake control (lots from 25-11-2026 + their CoA in ingredient_documents.lot_id; sign-off / reject via `qa_review_lot()`, right `qa_signoff`; CoA upload with inventory edit), THT (`qa-best-before.js`: lot_balances + lots with stock past or within 7 days of best_before_date, inventory view right; a decision is an insert into lot_best_before_reviews (append only, right `qa_signoff`), an extension also updates lots.best_before_date under the lots policy, inventory edit right), Product sheets and Allergens (allergen declaration and cross-contamination per ingredient; ingredients, ingredient_documents, document_types; cross-contamination per recipe (VITAL) via `recipe-vital.js` with the QA check per recipe version in recipe_vital_checks, right `qa_signoff`) |
| `lab.html` (menu: Chemical / Physical) | lab (Result entry: edit; Status by tank, Physical results: view lab or batches) | lab_samples, lab_results, lab_parameters (its `instrument` makes the Result entry tabs), lab_sample_types + lab_sample_type_parameters (beer now; CIP, water … later, each with its own analyses; only beer has a stage and is judged against the spec bible), lab_spec_rules, batches, batch_hbts, tanks, recipes; "Add sample" makes a lab_samples row and one empty lab_results row per analysis, whose limits the trigger `lab_results_prepare()` copies from `lab_spec_limits()` (spec bible + recipe target); the verdict is set by `lab_judge()` on save; colours while typing via `lab.js`. Manual input only: no booking from Cellar / Processing yet. Add sample lists the analyses per instrument group, none ticked at the start, with Select all / Deselect all per group. Micro agars can be ticked in Add sample and New request: the sample then waits in the micro queue of `lab-micro.html`. Tab Excel import (lab edit): reads the Metingen sheet of the control charts or micro workbook in the browser with ExcelJS (`lab-import.js`; it tells them apart by the header row) and saves through `lab_import_samples()`. Tab Requests: Lab asks the floor for a sample (lab_requests + lab_request_parameters: batch, stage, tank / HBT, sample point, analyses, reason, due time) and cancels with a reason |
| `lab-charts.html` (menu: Reports QC; tabs Control charts / FTR report / Micro trends) | lab or batches (view) | lab_results + lab_samples (beer samples; each point keeps the limits it was judged against), lab_parameters, batches, recipes; tab Control charts: one beer and one physical parameter, place and period, stat tiles, SVG chart with TL / CL / target, table view; link `?beer=&param=&stage=` from the batch Quality tab; tab FTR report: weekly FTR total / HBT / filling, without or only oxygen, off-spec samples of a week; tab Micro trends (`#micro`, own menu item): beer spoilers / hygiene failure rate per week or month and place, trend tiles, failed samples of a period; logic in `lab-report.js` and `lab-micro-trends.js` |
| `batch-quality.html` (batch report › Quality) | batches | lab_samples, lab_results, lab_parameters, lab_micro_plates + lab_micro_rounds, lab_requests; read only: tiles (out of spec, results, pending, FTR, open requests), physical results per stage (values link to the control chart), micro per sample with plate and status, lab requests; Release: per HBT Lab's state with the results of that HBT, Release / Block / Withdraw (lab edit) through `lab_hbt_decide()` with a reason (block, withdrawal, release of a blocked HBT), history |
| `lab-micro.html` (Micro) | lab (Rounds, Enter counts: edit; Micro results: view lab or batches) | lab_micro_rounds (round 1–4 of a plating day, read on), lab_micro_plates (position 0 flow cabinet, 1–5 samples, 6 negative control; volume), lab_samples (+ sample types flow_cabinet / negative_control, made per round with limit 0), lab_results.colony_count (→ cfu/100 ml by trigger, capped at 100); `lab_micro_start_round()` plates up to 5 queued samples with their agars, `lab_micro_delete_round()` undoes a round without counts; the day sheet prints from the browser; logic in `lab-micro.js` |
| `recipe-analytics.html` | analytics | batch_volume_balance (view), recipes; Losses via `recipe-losses.js` + `filling-report.js`; Brewhouse efficiency via `brewhouse-efficiency.js` + `batch-ingredients.js` from batch_brews, batches, batch_ingredients (+ ingredients.extract_pct); writes batch_brews.efficiency_accepted_* (Mark as good, batches edit right) |
| `suppliers.html` | suppliers (own rights row, copied from Inventory) | Databases › Suppliers & brewers: suppliers (+ `product`), breweries, contacts (people data: not for `claude_reader`); use counts from ingredients, lots, contracts, recipes. Manages names, active, brewery order (moved here from Settings) |
| `settings.html` | settings (group Quality Assurance: settings_qa) | Spec bible (`lab-spec-admin.js`): lab_spec_rules (a band includes band_from and ends before band_to; condition_text and spec_text are shown only, a rule without limits is not used for judging), lab_spec_versions, lab_parameters, lab_spec_rules_history; units, ingredient_categories, document_types, ingredient_declarations, water_settings (+ _history), cellar_action_tags, cellar_plan_parts (`apply_cellar_plan_order()`), recipe_ingredients (count), Breweries and Suppliers sections link to `suppliers.html` (`lots.supplier` and `ingredients.supplier/_2/_3` reference `suppliers(name)` on update cascade) |
| `packaging.html` (Packaged goods) | products (tab Products & EAN), packaging (tabs SKUs, Materials) | tab Products & EAN (`products-tab.js`): products, product_articles (EAN per SKU), recipe_default_products (default product per recipe group); tabs SKUs / Materials: packaging_articles (SKUs; drag to set `sort_order` = order on the Filling report) + packaging_article_materials (bill of materials; drag to set `sort_order` = order of the book-out materials), packaging_materials (category, reorder level for the packaging stock to come), filling_session_articles/_materials (count, to block deleting what is booked) |
| `products.html` | — | redirect to `packaging.html#products` (old links) |
| `tasting.html` | tasting (view = taste) | only `sensory.my_tests()` and `sensory.save_rating()` + attributes, aromas, aroma_links; phone first |
| `tasting-admin.html` | tasting (edit = manage tests) | sensory: tests, samples, programs, taste_profiles, aromas, aroma_links, filled_samples, recipe_profiles and sample_results (views), `save_test()`, `test_results()`; storage bucket `tasting-images` |
| `tasting-reports.html` | tasting (edit = manage tests) | sensory: programs, sample_results (view), `attendance()`; read-only: results per batch, score tracker, spider diagram, attendance |
| `gebruikers.html` | admin only (`user_management`) | users (incl. `report_subscriptions`), roles, `admin_get_last_logins()`, Edge Function `generate-invite-link` (sends the invitation) |
| `rollen.html` | admin only (`role_management`) | roles, role_permissions, permission_modules; one tab per menu header (module grouped by its `nav.js` group, fixed group for modules without a menu item) |
| `status.html` | admin only | counts on batches, recipes, ingredients, users |

---

## 4a. Sensory (schema `sensory`)

Replaces DraughtLab. Must be under *Exposed schemas* (§3.1).

- **Rights**: module `tasting`. View = taste (every role), edit = manage tests
  (admin, QA, Head brewer). Tasters cannot read tests, samples or ratings
  directly: `my_tests()` returns the open tests with only their own ratings,
  and hides the beer of a blind test until it is closed. Managers cannot
  change a rating, only leave it out (`ratings.is_excluded`).
- **Deleting a test with ratings** is its own right: module `tasting_deletion`
  ("Delete tests", admin only by default) via `delete_test()`. A test without
  ratings can be deleted by every manager.
- **Imported results** (DraughtLab): `import_test()`, admin only, from a file in
  Manage tests. `samples.source_ref` = the DraughtLab id, so nothing comes in
  twice. `ratings.taster_name` = taster without an account (then no `user_id`).
- **Program → test → sample → rating**. The program sets the defaults; the
  test type (`true_to_brand`, `hedonic`, `description`) is per sample, so one
  test can mix them. A sample is a filled batch + HBT + package, a recipe with a
  trial number, or a beer we did not brew (`guest_brewery`, `guest_beer`; not for
  True to Brand). `ratings.submitted_at` empty = draft.
- **Taste profile** (targets, picture, name for tasters) belongs to
  the recipe *group* (`recipe_group_id`), so it holds for every version.
- A beer without all four target texts (`filled_samples.has_target` false) is
  flagged in a new test: it may need a Description test first. The column
  `taste_profiles.is_core` is no longer used.
- **Scales** are data (`attributes`); level = position in `levels`, color = SRM.
- **Test session** on screen = `tests`; the kinds of test (True to Brand, …) are
  `TASTING_TYPES` + `TASTING_TYPE_INFO` in `tasting.js`.
- **Aroma intensity**: `rating_aromas.intensity` 1-10, asked in a Description
  test; empty in older ratings and the import. Spider diagram:
  `sample_results.profile` + `tasteProfile()` (not named = 0).
- **Aromas**: up to three levels; `is_compound` = chemicals, with what they
  smell of in `aroma_links`. The recipe editor uses the same list without the
  chemicals (built-in list as fallback).
- **Reports** read `sample_results`: one row per sample with sums per aspect, so
  HBTs add up with every rating counted once. Left-out ratings do not count,
  except for attendance.
- A batch that is in a test cannot be deleted.

---

## 5. How to change things

### 5.1 New page
1. Standard script order (§2). Call `initJopenNav()`.
2. Pick an existing permission module or add one (§5.3).
3. Use helpers from `jopen-utils.js`; do not copy them into the page.
4. Calculations that another page or app may need → a separate module with
   a test (see `water-salts.js` + `tests/water-salts.test.js`).
5. Styles: reuse `jopen-shared.css`; page-specific CSS only for what is
   really unique. Tabs, switches and side menus use `.jopen-tabs`,
   `.jopen-seg` and `.jopen-side` (see `docs/ui-style.md`).
6. Add the page to the table in §4.

### 5.2 New table or column
1. Brewery app: `public`; separate app: its own schema (§3.1). Names per §3.2 and the glossary.
2. Migration file in `supabase/migrations/` (§5.4), idempotent where possible.
3. RLS on, policies via the permission helpers, DELETE consistent with EDIT.
4. Check it does not duplicate an existing field.

### 5.3 New app on the same database
1. New schema (§3.1), exposed in the Data API and granted.
2. Users and roles come from `public`; add permission modules for the new app.
   Read views on shared data live in the app's own schema (§3.1).
3. Shared master data (ingredients, …) by foreign key — never copied.
4. Own HTML pages (or repo) but the same `config.js` pattern and helpers.
5. Add a section to this file.

### 5.4 Database changes (migrations)
- `supabase/migrations/` is **followed by Supabase's GitHub integration: a
  new file there is executed on production when pushed to `main`.**
- Additive changes may go that way. Destructive changes (DROP, data
  rewrites) are reviewed with Jaap first.
- When a change is run by hand in the SQL Editor (needed while the MCP
  connector cannot run destructive DDL): register the version in
  `supabase_migrations.schema_migrations` **before** pushing the file, so the
  integration skips it. Details: `supabase/migrations/README.md`.
- Never put a baseline/full dump in `migrations/`. The baseline is
  `supabase/schema.sql` on branch `schema-snapshot`.
- Bulk or risky data changes: dry run with `BEGIN … ROLLBACK` first; Jaap
  reviews proposed changes in a spreadsheet.
- Always check the live schema (`information_schema`, `pg_policies`) before
  changing anything; do not trust docs or old summaries.

---

## 6. Safety nets

| What | Where |
|---|---|
| Nightly database backup + trial restore | `.github/workflows/daily-backup.yml` → private `Jopen_Database_Backup` |
| Nightly storage mirror | same workflow → private `Jopen_Storage_Backup` |
| Weekly restore test | `.github/workflows/restore-test.yml` |
| Guard on every push / PR | `.github/workflows/guard.yml` → `tools/ci_guard.py` (no copies of `jopen-utils.js` / `brew-calculations.js` functions; snake_case English names in new migrations, with `-- naming-ok: <name>` for a deliberate exception; no page-own tab styles, see `docs/ui-style.md`), `node --check`, `tests/*.test.js` |
| Drift detection | `.github/workflows/schema-snapshot.yml` → `supabase/schema.sql` on branch `schema-snapshot` (not on `main`, which is protected); a commit "Schema gewijzigd" there without a matching migration = drift |
| Protected `main` | ruleset: no direct pushes, pull request + green Guard required (security phase 2) |
| Audit trail | `batch_audit_log` (batch header and all batch child tables) and `inventory_audit_log` (lots, stock_movements): old/new row, who, when; append-only for app users (security phase 6) |
| Upload limits | storage buckets accept only PDF / Office / JPEG / PNG (no SVG), max 25 MB (security phase 6) |
| Secrets only for `main` | Actions secrets in environment `production` (deployment branches: `main` only); backup, restore-test and snapshot jobs declare it (security phase 3) |
| Restore manual | `.github/backup/RESTORE.md` |
| Recovery plan | `docs/security/recovery-plan.md`: data-loss and recovery targets, first steps per incident, what is not in the backup, secret rotation, yearly drill |

---

## 6a. Translation layer (until every page is translated)

The database is English; a lot of page code is still Dutch. Instead of
rewriting every page at once, the boundary between the two is the query:

- **Reading:** select strings alias English columns to the old property
  name, so the page logic is untouched:
  `.from('lots').select('id, lotcode:lot_code, eenheid:unit')`.
  Renamed embedded tables are aliased the same way:
  `grondstof_lots:lots(lotcode:lot_code)`.
- **Whole rows** (`select('*')`, or the row returned by `.insert().select()`):
  rename the result back with `fromDb('<table>', row)` or, inside a
  `Promise.all`, `.then(r => fromDbResult('<table>', r))`. Columns that
  never had a Dutch name (e.g. `brewhouse_recipe_name_wp`) keep their
  English key.
- **Filters / order:** always the English column and English values:
  `.eq('version_status', 'current')`.
- **Writing:** payloads built with Dutch keys go through
  `toDb('<table>', row)` from `db-legacy-names.js` (generated from
  `supabase/rename-map.json`; load it on pages that write).
- **Status values** are English codes everywhere (data, filters,
  comparisons). Batch status: planned/brewing/fermenting/processing/filling/
  completed. Users see labels; the recipe value lists and their labels
  live in `recipe-values.js` (location, status, addition type, beer
  risk/status). The Excel batch report still gets the Dutch beer risk/status
  text, because the template's conditional formatting matches on it.
- **JSON snapshots** (`brew_planning_history.before/after`,
  `product_sheets.sync_snapshot`, `water_settings_history.data`) use the
  English column names as keys; read them with those keys, not via aliases.
- When a page is translated to English, its aliases and `toDb()`/`fromDb()`
  calls go away. Search for `toDb(`, `fromDb` and `:` aliases to find what is
  left.
- New code never uses the layer: English names end to end.

## 6b. E-mail (database@jopenbier.nl)
All mail from the app goes out from `database@jopenbier.nl` through
Microsoft Graph (Entra ID app registration, application permission
`Mail.Send`, client-credentials flow), never from the browser:

| Mail | Sent by |
|---|---|
| Invitation (Users page, "Create account" / "Resend invitation") | `generate-invite-link` with `send: true` |
| Password reset ("Forgot password" on the login page) | `auth-email` = Supabase Auth Send Email Hook |
| Invitation from the Supabase Dashboard | `auth-email` |

- Shared code in `supabase/functions/_shared/`: `graph-mail.ts` (token,
  send, log) and `email-templates.ts` (English HTML templates).
- Every attempt (sent or failed) is a row in `email_log`, written by the
  functions only; readable with `user_management` view rights.
- Links in account mail point to `accept-invite.html?token_hash=…`, never to
  Supabase's `/auth/v1/verify` (mail scanners would use up the token).
- Edge Function secrets (Dashboard > Edge Functions > Secrets, never in the
  repo): `MS_TENANT_ID`, `MS_CLIENT_ID`, `MS_CLIENT_SECRET`, `MAIL_SENDER`,
  `SEND_EMAIL_HOOK_SECRET`. The client secret expires (IT sets the date):
  renew it before then or invitations and password resets stop.
- `auth-email` is deployed with `verify_jwt = false`; it checks the hook
  signature instead.

## 7. Language of code

- **New code is English**: identifiers, comments, commit messages.
- Existing Dutch code stays until it is substantially reworked. When a large
  part of a page or block is being changed, ask Jaap whether to translate
  that whole block in the same go.
- UI labels are English. A doubtful translation is always checked with Jaap.
