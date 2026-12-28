-- Tasting (wishlist #6, Jaap 28-12-2026): replaces DraughtLab. A separate app
-- on the same database, so its own schema (ARCHITECTURE.md §3.1, §5.3).
-- After this migration: add `sensory` under Project Settings > Data API >
-- Exposed schemas, otherwise the pages cannot reach it.
--
-- Rights, module `tasting`: view = taste (every role), edit = make tests, see
-- all results, taste profiles, aroma list (QA, Head brewer, admin).
-- Tasters never read the tables: my_tests() gives them the open tests and only
-- their own ratings, and leaves out what the beer is while a blind test is
-- open. save_rating() is the only way to write a rating.
-- Additive: only new objects.

insert into public.permission_modules (module_key, name, sort_order)
values ('tasting', 'Tasting (edit = manage tests)', 17)
on conflict (module_key) do nothing;

insert into public.role_permissions (role_id, module_key, can_view, can_edit, can_delete)
select r.id, 'tasting', true, m.manages, m.manages
from public.roles r
cross join lateral (select r.name in ('admin', 'QA', 'Head brewer') as manages) m
on conflict do nothing;

create schema if not exists sensory;
revoke all on schema sensory from public;
grant usage on schema sensory to authenticated, service_role;
comment on schema sensory is 'Tasting app: test programs, tests, samples, ratings, taste profiles, aroma list. Holds people data (who rated what).';

-- ------------------------------------------------------------------ programs
create table if not exists sensory.programs (
  id bigint generated always as identity primary key,
  name text not null constraint programs_name_check check (btrim(name) <> ''),
  test_type text not null constraint programs_test_type_check check (test_type in ('true_to_brand', 'hedonic', 'description')),
  sample_source text not null default 'filling' constraint programs_sample_source_check check (sample_source in ('filling', 'trial')),
  weeks_back integer not null default 1 constraint programs_weeks_back_check check (weeks_back between 0 and 104),
  is_blind boolean not null default false,
  is_active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() constraint programs_created_by_fkey references public.users (id) on delete set null,
  updated_at timestamptz not null default now()
);
create unique index if not exists programs_name_key on sensory.programs (lower(btrim(name)));
comment on table sensory.programs is 'Why we taste (weekly core beer, warm room, complaint, …). Defaults for a new test.';
comment on column sensory.programs.weeks_back is 'Filling week proposed for a new test, in weeks before the current one.';

insert into sensory.programs (name, test_type, sample_source, weeks_back, is_blind, sort_order) values
  ('Weekly core beer', 'true_to_brand', 'filling', 1, false, 10),
  ('Weekly NPI', 'hedonic', 'filling', 1, false, 20),
  ('Warm room', 'hedonic', 'filling', 5, false, 30),
  ('NPI development', 'hedonic', 'trial', 0, false, 40),
  ('Complaint', 'hedonic', 'filling', 1, false, 50),
  ('Description', 'description', 'filling', 1, false, 60)
on conflict do nothing;

-- --------------------------------------------------------------------- tests
create table if not exists sensory.tests (
  id bigint generated always as identity primary key,
  program_id bigint not null constraint tests_program_id_fkey references sensory.programs (id),
  name text not null constraint tests_name_check check (btrim(name) <> ''),
  opens_on date not null,
  closes_on date not null,
  closed_at timestamptz,
  is_blind boolean not null default false,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() constraint tests_created_by_fkey references public.users (id) on delete set null,
  updated_at timestamptz not null default now(),
  constraint tests_dates_check check (closes_on >= opens_on)
);
create index if not exists idx_tests_program on sensory.tests (program_id);
comment on column sensory.tests.closed_at is 'Closed by hand before closes_on; null = open from opens_on up to and including closes_on.';

-- ------------------------------------------------------------------- samples
-- The test type is per sample: one weekly test can hold True to Brand beers
-- next to a Description beer.
create table if not exists sensory.samples (
  id bigint generated always as identity primary key,
  test_id bigint not null constraint samples_test_id_fkey references sensory.tests (id) on delete cascade,
  test_type text not null constraint samples_test_type_check check (test_type in ('true_to_brand', 'hedonic', 'description')),
  batch_id bigint constraint samples_batch_id_fkey references public.batches (id),
  tank_id bigint constraint samples_tank_id_fkey references public.tanks (id),
  package_format text,
  filled_on date,
  recipe_id bigint constraint samples_recipe_id_fkey references public.recipes (id),
  sample_code text,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  constraint samples_origin_check check (
    (batch_id is not null and recipe_id is null)
    or (batch_id is null and recipe_id is not null and btrim(coalesce(sample_code, '')) <> ''))
);
create index if not exists idx_samples_test on sensory.samples (test_id);
create index if not exists idx_samples_batch on sensory.samples (batch_id);
create index if not exists idx_samples_recipe on sensory.samples (recipe_id);
comment on table sensory.samples is 'A beer in a test: a filled batch (recipe via the batch) or a trial sample (recipe_id + sample_code).';
comment on column sensory.samples.tank_id is 'HBT the sample was filled from.';
comment on column sensory.samples.filled_on is 'First filling day of this batch, HBT and package in the chosen week.';

-- ------------------------------------------------------------ taste profiles
create table if not exists sensory.taste_profiles (
  recipe_group_id uuid primary key,
  display_name text,
  is_core boolean not null default false,
  visual text,
  aroma text,
  taste text,
  mouthfeel text,
  image_path text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid() constraint taste_profiles_updated_by_fkey references public.users (id) on delete set null
);
comment on table sensory.taste_profiles is 'Target per recipe, for all its versions (recipes.recipe_group_id).';
comment on column sensory.taste_profiles.display_name is 'Name tasters see; empty = default product of the recipe, else the recipe name.';
comment on column sensory.taste_profiles.image_path is 'Picture in storage bucket tasting-images.';

-- ---------------------------------------------------------------- attributes
create table if not exists sensory.attributes (
  code text primary key,
  category text not null constraint attributes_category_check check (category in ('visual', 'taste', 'mouthfeel')),
  name text not null,
  levels text[],
  is_extra boolean not null default false,
  sort_order integer not null
);
comment on table sensory.attributes is 'Sliders of the Description test. levels: labels of level 1, 2, …; null = beer color, level is the SRM value (2-40).';

insert into sensory.attributes (code, category, name, levels, is_extra, sort_order) values
  ('color', 'visual', 'Color', null, false, 10),
  ('haze', 'visual', 'Haze', '{Clear,Low,Moderate,Heavy}', false, 20),
  ('particulate_size', 'visual', 'Particulate size', '{None,Small,Medium,Large}', false, 30),
  ('foam_color', 'visual', 'Foam color', '{White,Light Brown,Brown,Dark Brown,Black}', false, 40),
  ('lacing', 'visual', 'Lacing', '{None,Light,Moderate,Strong}', false, 50),
  ('foam_quantity', 'visual', 'Foam quantity', '{None,Thin,Moderate,Thick}', false, 60),
  ('foam_dispersion', 'visual', 'Foam dispersion', '{Dispersed,Moderate,Dense}', true, 70),
  ('foam_retention', 'visual', 'Foam retention', '{Weak,Moderate,Strong}', true, 80),
  ('sweet', 'taste', 'Sweet', '{None,Low,Medium,High}', false, 110),
  ('salty', 'taste', 'Salty', '{None,Low,Medium,High}', false, 120),
  ('sour', 'taste', 'Sour', '{None,Low,Medium,High}', false, 130),
  ('bitter', 'taste', 'Bitter', '{None,Low,Medium,High}', false, 140),
  ('umami', 'taste', 'Umami', '{None,Low,Medium,High}', true, 150),
  ('mineral', 'taste', 'Mineral', '{None,Low,Medium,High}', true, 160),
  ('metallic', 'taste', 'Metallic', '{None,Low,Medium,High}', true, 170),
  ('fatty', 'taste', 'Fatty', '{None,Low,Medium,High}', true, 180),
  ('sweet_linger', 'taste', 'Sweet linger', '{None,Low,Medium,High}', true, 190),
  ('sour_linger', 'taste', 'Sour linger', '{None,Low,Medium,High}', true, 200),
  ('bitter_linger', 'taste', 'Bitter linger', '{None,Low,Medium,High}', true, 210),
  ('body', 'mouthfeel', 'Body', '{Thin,Medium,Thick}', false, 310),
  ('carbonation', 'mouthfeel', 'Carbonation', '{None,Low,Medium,High}', false, 320),
  ('alcohol', 'mouthfeel', 'Alcohol', '{None,Low,Medium,High}', false, 330),
  ('mouthwatering', 'mouthfeel', 'Mouthwatering', '{None,Low,Medium,High}', false, 340),
  ('astringency', 'mouthfeel', 'Astringency', '{None,Low,Medium,High}', false, 350),
  ('spicy', 'mouthfeel', 'Spicy', '{None,Low,Medium,High}', false, 360)
on conflict (code) do nothing;

-- -------------------------------------------------------------------- aromas
create table if not exists sensory.aromas (
  id bigint generated always as identity primary key,
  parent_id bigint constraint aromas_parent_id_fkey references sensory.aromas (id),
  name text not null constraint aromas_name_check check (btrim(name) <> ''),
  is_compound boolean not null default false,
  note text,
  is_active boolean not null default true,
  sort_order integer not null default 0,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint aromas_parent_check check (parent_id <> id)
);
create unique index if not exists aromas_name_key on sensory.aromas (lower(btrim(name)));
create index if not exists idx_aromas_parent on sensory.aromas (parent_id);
comment on table sensory.aromas is 'Aroma list (group > sub group > aroma) for the tastings and the recipe flavor keywords.';
comment on column sensory.aromas.is_compound is 'Chemical (Diacetyl, …); aroma_links says what it smells of.';
comment on column sensory.aromas.is_active is 'false = hidden: no longer offered, kept in old ratings.';

create table if not exists sensory.aroma_links (
  compound_id bigint not null constraint aroma_links_compound_id_fkey references sensory.aromas (id) on delete cascade,
  aroma_id bigint not null constraint aroma_links_aroma_id_fkey references sensory.aromas (id) on delete cascade,
  primary key (compound_id, aroma_id),
  constraint aroma_links_check check (compound_id <> aroma_id)
);
create index if not exists idx_aroma_links_aroma on sensory.aroma_links (aroma_id);

-- Main groups, sub groups, aromas; then the chemicals and what they smell of.
insert into sensory.aromas (parent_id, name, is_compound, sort_order)
select null, v.name, v.name = 'Chemical', v.ord::integer * 10
from unnest(array['Fruity', 'Floral', 'Sweet Aromatic', 'Spicy', 'Herbaceous', 'Grassy', 'Earthy', 'Woody', 'Nutty', 'Cereal', 'Burnt', 'Stale', 'Dairy', 'Rotten', 'Vegetal', 'Medicinal', 'Solvent', 'Alcoholic', 'Metallic', 'Chemical']) with ordinality v(name, ord)
on conflict do nothing;

insert into sensory.aromas (parent_id, name, sort_order)
select p.id, v.name, v.ord * 10
from (values
  ('Fruity', 'Citrus', 1), ('Fruity', 'Tropical', 2), ('Fruity', 'Stone Fruit', 3), ('Fruity', 'Berry', 4), ('Fruity', 'Pomme', 5),
  ('Fruity', 'Melon', 6), ('Fruity', 'Dried Fruit', 7)
) v(parent, name, ord)
join sensory.aromas p on p.name = v.parent and p.parent_id is null
on conflict do nothing;

insert into sensory.aromas (parent_id, name, sort_order)
select p.id, v.name, v.ord * 10
from (values
  ('Citrus', 'Grapefruit', 1), ('Citrus', 'Orange', 2), ('Citrus', 'Lemon', 3), ('Citrus', 'Lime', 4),
  ('Citrus', 'Yuzu', 5), ('Tropical', 'Mango', 6), ('Tropical', 'Pineapple', 7), ('Tropical', 'Papaya', 8),
  ('Tropical', 'Banana', 9), ('Tropical', 'Lychee', 10), ('Tropical', 'Guava', 11), ('Tropical', 'Passion Fruit', 12),
  ('Tropical', 'Coconut', 13), ('Tropical', 'Dragonfruit', 14), ('Stone Fruit', 'Peach', 15), ('Stone Fruit', 'Apricot', 16),
  ('Stone Fruit', 'Nectarine', 17), ('Stone Fruit', 'Cherry', 18), ('Stone Fruit', 'Plum', 19), ('Berry', 'Raspberry', 20),
  ('Berry', 'Strawberry', 21), ('Berry', 'Blueberry', 22), ('Berry', 'Blackberry', 23), ('Berry', 'Concord Grape', 24),
  ('Berry', 'Muscat Grape', 25), ('Berry', 'Gooseberry', 26), ('Berry', 'Black Currant/Catty', 27), ('Berry', 'Red Currant', 28),
  ('Berry', 'Red Fruit', 29), ('Pomme', 'Green Apple', 30), ('Pomme', 'Red Apple', 31), ('Pomme', 'Pear', 32),
  ('Pomme', 'Cider', 33), ('Melon', 'Cantaloupe', 34), ('Melon', 'Honeydew', 35), ('Melon', 'Cucumber', 36),
  ('Melon', 'Watermelon', 37), ('Dried Fruit', 'Prune', 38), ('Dried Fruit', 'Fig', 39), ('Dried Fruit', 'Date', 40),
  ('Dried Fruit', 'Raisin', 41), ('Floral', 'Geranium', 42), ('Floral', 'Rose', 43), ('Floral', 'Citronella', 44),
  ('Floral', 'Lavender', 45), ('Floral', 'Lilac', 46), ('Floral', 'Chamomile', 47), ('Floral', 'Honeysuckle', 48),
  ('Floral', 'Jasmine', 49), ('Floral', 'Lily', 50), ('Floral', 'Violet', 51), ('Floral', 'Perfume', 52),
  ('Sweet Aromatic', 'Caramel', 53), ('Sweet Aromatic', 'Honey', 54), ('Sweet Aromatic', 'Toffee', 55), ('Sweet Aromatic', 'Chocolate', 56),
  ('Sweet Aromatic', 'Brown Sugar', 57), ('Sweet Aromatic', 'Burnt Sugar', 58), ('Sweet Aromatic', 'Molasses', 59), ('Sweet Aromatic', 'Vanilla', 60),
  ('Sweet Aromatic', 'Bubblegum', 61), ('Sweet Aromatic', 'Frosting', 62), ('Sweet Aromatic', 'Marshmallow', 63), ('Sweet Aromatic', 'Pie Crust', 64),
  ('Sweet Aromatic', 'Maple Syrup', 65), ('Sweet Aromatic', 'Cola', 66), ('Spicy', 'Black Pepper', 67), ('Spicy', 'White Pepper', 68),
  ('Spicy', 'Nutmeg', 69), ('Spicy', 'Allspice', 70), ('Spicy', 'Clove', 71), ('Spicy', 'Juniper', 72),
  ('Spicy', 'Licorice/Anise', 73), ('Spicy', 'Coriander', 74), ('Spicy', 'Cinnamon', 75), ('Spicy', 'Ginger', 76),
  ('Spicy', 'Caraway', 77), ('Herbaceous', 'Black Tea', 78), ('Herbaceous', 'Green Tea', 79), ('Herbaceous', 'Mint', 80),
  ('Herbaceous', 'Rosemary', 81), ('Herbaceous', 'Dill', 82), ('Herbaceous', 'Thyme', 83), ('Grassy', 'Fresh Cut Grass', 84),
  ('Grassy', 'Lemongrass', 85), ('Grassy', 'Green Leaves', 86), ('Grassy', 'Hay', 87), ('Grassy', 'Dry Leaves', 88),
  ('Earthy', 'Musty', 89), ('Earthy', 'Soil', 90), ('Earthy', 'Barnyard', 91), ('Earthy', 'Marsh/Moss', 92),
  ('Earthy', 'Mushroom', 93), ('Earthy', 'Beet', 94), ('Woody', 'Pine', 95), ('Woody', 'Resinous', 96),
  ('Woody', 'Cedar', 97), ('Woody', 'Tobacco', 98), ('Woody', 'Sandalwood', 99), ('Woody', 'Eucalyptus', 100),
  ('Woody', 'Spruce', 101), ('Woody', 'Oak', 102), ('Nutty', 'Walnut', 103), ('Nutty', 'Almond', 104),
  ('Nutty', 'Peanut', 105), ('Nutty', 'Hazelnut', 106), ('Cereal', 'Grainy', 107), ('Cereal', 'White Bread', 108),
  ('Cereal', 'Water Cracker', 109), ('Cereal', 'Bread Dough', 110), ('Cereal', 'Graham Cracker', 111), ('Cereal', 'Breakfast Cereal', 112),
  ('Cereal', 'Biscuit', 113), ('Cereal', 'Toast', 114), ('Cereal', 'Corn Chip', 115), ('Cereal', 'Malty', 116),
  ('Burnt', 'Coffee', 117), ('Burnt', 'Smoke', 118), ('Burnt', 'Struck Match', 119), ('Stale', 'Leather', 120),
  ('Stale', 'Paper', 121), ('Stale', 'Cardboard', 122), ('Stale', 'Waxy', 123), ('Stale', 'Goat Hair', 124),
  ('Stale', 'Wet Dog', 125), ('Stale', 'Meaty/Soy Sauce', 126), ('Stale', 'Mousy', 127), ('Dairy', 'Butter', 128),
  ('Dairy', 'Butterscotch', 129), ('Dairy', 'Sour Milk', 130), ('Dairy', 'Cheese', 131), ('Dairy', 'Yogurt', 132),
  ('Rotten', 'Sweat', 133), ('Rotten', 'Boiled Egg', 134), ('Rotten', 'Rotten Garbage', 135), ('Rotten', 'Fecal', 136),
  ('Rotten', 'Baby Vomit', 137), ('Rotten', 'Rotten Cheese', 138), ('Rotten', 'Fish', 139), ('Rotten', 'Lightstruck/Skunky', 140),
  ('Rotten', 'Rotten Vegetable', 141), ('Vegetal', 'Onion', 142), ('Vegetal', 'Green Onion', 143), ('Vegetal', 'Fried Onion', 144),
  ('Vegetal', 'Green Bell Pepper', 145), ('Vegetal', 'Garlic', 146), ('Vegetal', 'Canned Corn', 147), ('Vegetal', 'Tomato Paste', 148),
  ('Vegetal', 'Cooked Cabbage', 149), ('Vegetal', 'Celery', 150), ('Vegetal', 'Carrot', 151), ('Vegetal', 'Cooked Potato', 152),
  ('Vegetal', 'Baked Beans', 153), ('Vegetal', 'Black Olive', 154), ('Vegetal', 'Cooked Vegetable', 155), ('Medicinal', 'Band-Aid', 156),
  ('Medicinal', 'Plastic', 157), ('Medicinal', 'Shower Curtain', 158), ('Medicinal', 'Antiseptic', 159), ('Medicinal', 'Garden Hose', 160),
  ('Medicinal', 'Cough Syrup', 161), ('Solvent', 'Vinegar', 162), ('Solvent', 'Paint Thinner', 163), ('Solvent', 'Nail Polish Remover', 164),
  ('Solvent', 'Petroleum/Diesel', 165), ('Alcoholic', 'Sherry', 166), ('Alcoholic', 'Red Wine', 167), ('Alcoholic', 'White Wine', 168),
  ('Alcoholic', 'Rum', 169), ('Alcoholic', 'Whiskey', 170)
) v(parent, name, ord)
join sensory.aromas p on p.name = v.parent
on conflict do nothing;

insert into sensory.aromas (parent_id, name, is_compound, note, sort_order)
select p.id, v.name, true, v.note, v.ord * 10
from (values
  ('2-Acetyl Pyridine', null::text, 1), ('4-Ethyl Guaiacol', null::text, 2), ('4-Ethyl Phenol', null::text, 3),
  ('4-Vinyl Guaiacol', null::text, 4), ('Acetaldehyde', null::text, 5), ('Acetic Acid', null::text, 6),
  ('Acetylpyridine', null::text, 7), ('Benzaldehyde', null::text, 8), ('Butyric Acid', null::text, 9),
  ('Caprylic Acid', null::text, 10), ('Catty', null::text, 11), ('Chlorophenol', null::text, 12),
  ('Cis-3-Hexenal', null::text, 13), ('Cis-3-Hexenol', null::text, 14), ('Citric Acid', 'Tastes sour', 15),
  ('Citronellol', null::text, 16), ('Damascenone', null::text, 17), ('Diacetyl', null::text, 18),
  ('Dimethyl Sulfide', null::text, 19), ('Ethyl Acetate', null::text, 20), ('Ethyl Butyrate', null::text, 21),
  ('Ethyl Hexanoate', null::text, 22), ('Geosmin', null::text, 23), ('Geraniol', null::text, 24),
  ('Guaiacol', null::text, 25), ('Hydrogen Sulfide (H2S)', null::text, 26), ('Indole', null::text, 27),
  ('Isoamyl Acetate', null::text, 28), ('Isovaleric Acid', null::text, 29), ('Kerosine', null::text, 30),
  ('Lactic Acid', 'Tastes sour', 31), ('Limonene', null::text, 32), ('Linalool', null::text, 33),
  ('Mercaptan', null::text, 34), ('Methional', null::text, 35), ('Myrcene', null::text, 36),
  ('Styrene', null::text, 37), ('Sulfur Dioxide (SO2)', null::text, 38), ('Trans-2-Nonenal', null::text, 39),
  ('Trichloroanisol', null::text, 40), ('Vanillin', null::text, 41)
) v(name, note, ord)
join sensory.aromas p on p.name = 'Chemical' and p.parent_id is null
on conflict do nothing;

insert into sensory.aroma_links (compound_id, aroma_id)
select c.id, a.id
from (values
  ('2-Acetyl Pyridine', 'Biscuit'), ('4-Ethyl Guaiacol', 'Medicinal'), ('4-Ethyl Guaiacol', 'Spicy'), ('4-Ethyl Guaiacol', 'Clove'),
  ('4-Ethyl Guaiacol', 'Burnt'), ('4-Ethyl Guaiacol', 'Smoke'), ('4-Ethyl Phenol', 'Medicinal'), ('4-Ethyl Phenol', 'Band-Aid'),
  ('4-Ethyl Phenol', 'Earthy'), ('4-Ethyl Phenol', 'Barnyard'), ('4-Ethyl Phenol', 'Plastic'), ('4-Vinyl Guaiacol', 'Spicy'),
  ('4-Vinyl Guaiacol', 'Sweet Aromatic'), ('4-Vinyl Guaiacol', 'Clove'), ('4-Vinyl Guaiacol', 'Burnt'), ('4-Vinyl Guaiacol', 'Smoke'),
  ('4-Vinyl Guaiacol', 'Vanilla'), ('Acetaldehyde', 'Vegetal'), ('Acetaldehyde', 'Green Leaves'), ('Acetaldehyde', 'Green Apple'),
  ('Acetaldehyde', 'Grassy'), ('Acetaldehyde', 'Solvent'), ('Acetaldehyde', 'Fruity'), ('Acetic Acid', 'Vinegar'),
  ('Acetic Acid', 'Solvent'), ('Acetylpyridine', 'Cereal'), ('Acetylpyridine', 'Biscuit'), ('Benzaldehyde', 'Cherry'),
  ('Benzaldehyde', 'Woody'), ('Benzaldehyde', 'Sweet Aromatic'), ('Benzaldehyde', 'Burnt Sugar'), ('Benzaldehyde', 'Nutty'),
  ('Benzaldehyde', 'Almond'), ('Butyric Acid', 'Dairy'), ('Butyric Acid', 'Sweat'), ('Butyric Acid', 'Butter'),
  ('Butyric Acid', 'Cheese'), ('Butyric Acid', 'Fruity'), ('Caprylic Acid', 'Waxy'), ('Catty', 'Black Currant/Catty'),
  ('Catty', 'Fruity'), ('Chlorophenol', 'Medicinal'), ('Chlorophenol', 'Antiseptic'), ('Cis-3-Hexenal', 'Green Leaves'),
  ('Cis-3-Hexenal', 'Grassy'), ('Cis-3-Hexenal', 'Watermelon'), ('Cis-3-Hexenal', 'Fresh Cut Grass'), ('Cis-3-Hexenal', 'Fruity'),
  ('Cis-3-Hexenol', 'Waxy'), ('Cis-3-Hexenol', 'Banana'), ('Cis-3-Hexenol', 'Cucumber'), ('Cis-3-Hexenol', 'Vegetal'),
  ('Cis-3-Hexenol', 'Green Leaves'), ('Cis-3-Hexenol', 'Grassy'), ('Cis-3-Hexenol', 'Fresh Cut Grass'), ('Cis-3-Hexenol', 'Fruity'),
  ('Citronellol', 'Lychee'), ('Citronellol', 'Rose'), ('Citronellol', 'Citronella'), ('Citronellol', 'Lime'),
  ('Damascenone', 'Dried Fruit'), ('Damascenone', 'Woody'), ('Damascenone', 'Sweet Aromatic'), ('Damascenone', 'Strawberry'),
  ('Damascenone', 'Herbaceous'), ('Damascenone', 'Black Currant/Catty'), ('Damascenone', 'Raspberry'), ('Damascenone', 'Peach'),
  ('Damascenone', 'Earthy'), ('Damascenone', 'Dry Leaves'), ('Damascenone', 'Solvent'), ('Damascenone', 'Tobacco'),
  ('Damascenone', 'Honey'), ('Damascenone', 'Fruity'), ('Diacetyl', 'Butterscotch'), ('Diacetyl', 'Dairy'),
  ('Diacetyl', 'Butter'), ('Diacetyl', 'Earthy'), ('Dimethyl Sulfide', 'Vegetal'), ('Dimethyl Sulfide', 'Onion'),
  ('Dimethyl Sulfide', 'Tomato Paste'), ('Dimethyl Sulfide', 'Canned Corn'), ('Dimethyl Sulfide', 'Baked Beans'), ('Dimethyl Sulfide', 'Cooked Cabbage'),
  ('Ethyl Acetate', 'Solvent'), ('Ethyl Acetate', 'Fruity'), ('Ethyl Butyrate', 'Sweet Aromatic'), ('Ethyl Butyrate', 'Pineapple'),
  ('Ethyl Butyrate', 'Bubblegum'), ('Ethyl Butyrate', 'Fruity'), ('Ethyl Hexanoate', 'Waxy'), ('Ethyl Hexanoate', 'Licorice/Anise'),
  ('Ethyl Hexanoate', 'Spicy'), ('Ethyl Hexanoate', 'Green Apple'), ('Ethyl Hexanoate', 'Solvent'), ('Ethyl Hexanoate', 'Fruity'),
  ('Geosmin', 'Vegetal'), ('Geosmin', 'Soil'), ('Geosmin', 'Earthy'), ('Geraniol', 'Rose'),
  ('Geraniol', 'Lime'), ('Geraniol', 'Geranium'), ('Geraniol', 'Lemon'), ('Geraniol', 'Floral'),
  ('Geraniol', 'Fruity'), ('Guaiacol', 'Smoke'), ('Hydrogen Sulfide (H2S)', 'Boiled Egg'), ('Indole', 'Fecal'),
  ('Indole', 'Cheese'), ('Isoamyl Acetate', 'Banana'), ('Isoamyl Acetate', 'Solvent'), ('Isoamyl Acetate', 'Fruity'),
  ('Isovaleric Acid', 'Dairy'), ('Isovaleric Acid', 'Cheese'), ('Kerosine', 'Geranium'), ('Kerosine', 'Floral'),
  ('Kerosine', 'Petroleum/Diesel'), ('Kerosine', 'Solvent'), ('Limonene', 'Orange'), ('Limonene', 'Grassy'),
  ('Linalool', 'Woody'), ('Linalool', 'Spicy'), ('Linalool', 'Lavender'), ('Linalool', 'Coriander'),
  ('Linalool', 'Floral'), ('Linalool', 'Fruity'), ('Mercaptan', 'Boiled Egg'), ('Mercaptan', 'Vegetal'),
  ('Methional', 'Vegetal'), ('Methional', 'Cooked Potato'), ('Myrcene', 'Medicinal'), ('Myrcene', 'Resinous'),
  ('Myrcene', 'Woody'), ('Myrcene', 'Spicy'), ('Myrcene', 'Vegetal'), ('Myrcene', 'Geranium'),
  ('Myrcene', 'Herbaceous'), ('Myrcene', 'Pine'), ('Myrcene', 'Lemon'), ('Myrcene', 'Floral'),
  ('Myrcene', 'Grassy'), ('Myrcene', 'Celery'), ('Myrcene', 'Carrot'), ('Myrcene', 'Plastic'),
  ('Myrcene', 'Fruity'), ('Myrcene', 'Black Pepper'), ('Styrene', 'Medicinal'), ('Styrene', 'Plastic'),
  ('Sulfur Dioxide (SO2)', 'Struck Match'), ('Sulfur Dioxide (SO2)', 'Burnt'), ('Trans-2-Nonenal', 'Stale'), ('Trans-2-Nonenal', 'Waxy'),
  ('Trans-2-Nonenal', 'Cardboard'), ('Trans-2-Nonenal', 'Cucumber'), ('Trans-2-Nonenal', 'Vegetal'), ('Trans-2-Nonenal', 'Paper'),
  ('Trichloroanisol', 'Earthy'), ('Trichloroanisol', 'Musty'), ('Vanillin', 'Sweet Aromatic'), ('Vanillin', 'Vanilla')
) v(compound, aroma)
join sensory.aromas c on c.name = v.compound and c.is_compound
join sensory.aromas a on a.name = v.aroma and not a.is_compound
on conflict do nothing;

-- ------------------------------------------------------------------- ratings
create table if not exists sensory.ratings (
  id bigint generated always as identity primary key,
  sample_id bigint not null constraint ratings_sample_id_fkey references sensory.samples (id),
  user_id uuid not null constraint ratings_user_id_fkey references public.users (id),
  submitted_at timestamptz,
  is_excluded boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint ratings_sample_user_key unique (sample_id, user_id)
);
create index if not exists idx_ratings_user on sensory.ratings (user_id);
comment on column sensory.ratings.submitted_at is 'null = draft: not in the results.';
comment on column sensory.ratings.is_excluded is 'Left out of the averages by a test manager.';

-- One row per aspect for True to Brand; hedonic and description use `overall`.
create table if not exists sensory.rating_aspects (
  rating_id bigint not null constraint rating_aspects_rating_id_fkey references sensory.ratings (id) on delete cascade,
  aspect text not null constraint rating_aspects_aspect_check check (aspect in ('visual', 'aroma', 'taste', 'mouthfeel', 'overall')),
  is_true_to_brand boolean,
  score smallint constraint rating_aspects_score_check check (score between 1 and 9),
  comment text,
  primary key (rating_id, aspect)
);
comment on column sensory.rating_aspects.score is 'Hedonic scale: 1 = Dislike Extremely, 5 = Neither Like Nor Dislike, 9 = Like Extremely.';

create table if not exists sensory.rating_attributes (
  rating_id bigint not null constraint rating_attributes_rating_id_fkey references sensory.ratings (id) on delete cascade,
  attribute_code text not null constraint rating_attributes_attribute_code_fkey references sensory.attributes (code),
  level smallint not null,
  primary key (rating_id, attribute_code)
);
create index if not exists idx_rating_attributes_code on sensory.rating_attributes (attribute_code);

create table if not exists sensory.rating_aromas (
  id bigint generated always as identity primary key,
  rating_id bigint not null constraint rating_aromas_rating_id_fkey references sensory.ratings (id) on delete cascade,
  aroma_id bigint constraint rating_aromas_aroma_id_fkey references sensory.aromas (id),
  custom_name text,
  constraint rating_aromas_one_check check ((aroma_id is null) <> (btrim(coalesce(custom_name, '')) = '')),
  constraint rating_aromas_aroma_key unique (rating_id, aroma_id)
);
create index if not exists idx_rating_aromas_aroma on sensory.rating_aromas (aroma_id);

-- ----------------------------------------------------- updated_at + rights
do $do$
declare t text;
begin
  foreach t in array array['programs', 'tests', 'taste_profiles', 'aromas', 'ratings'] loop
    execute format('drop trigger if exists trg_%1$s_updated_at on sensory.%1$I', t);
    execute format('create trigger trg_%1$s_updated_at before update on sensory.%1$I for each row execute function public.set_updated_at()', t);
  end loop;

  -- Lists: read by every taster, written by test managers.
  foreach t in array array['programs', 'taste_profiles', 'aromas', 'aroma_links'] loop
    execute format('alter table sensory.%I enable row level security', t);
    execute format('drop policy if exists %1$s_select on sensory.%1$I', t);
    execute format('create policy %1$s_select on sensory.%1$I for select to authenticated using ((select public.can_view(''tasting'')) or (select public.can_view(''recipes'')))', t);
    execute format('drop policy if exists %1$s_insert on sensory.%1$I', t);
    execute format('create policy %1$s_insert on sensory.%1$I for insert to authenticated with check ((select public.can_edit(''tasting'')))', t);
    execute format('drop policy if exists %1$s_update on sensory.%1$I', t);
    execute format('create policy %1$s_update on sensory.%1$I for update to authenticated using ((select public.can_edit(''tasting''))) with check ((select public.can_edit(''tasting'')))', t);
    execute format('drop policy if exists %1$s_delete on sensory.%1$I', t);
    execute format('create policy %1$s_delete on sensory.%1$I for delete to authenticated using ((select public.can_delete(''tasting'')))', t);
    execute format('grant select, insert, update, delete on sensory.%I to authenticated', t);
  end loop;

  -- Tests and samples: test managers only (tasters use my_tests()).
  foreach t in array array['tests', 'samples'] loop
    execute format('alter table sensory.%I enable row level security', t);
    execute format('drop policy if exists %1$s_select on sensory.%1$I', t);
    execute format('create policy %1$s_select on sensory.%1$I for select to authenticated using ((select public.can_edit(''tasting'')))', t);
    execute format('drop policy if exists %1$s_insert on sensory.%1$I', t);
    execute format('create policy %1$s_insert on sensory.%1$I for insert to authenticated with check ((select public.can_edit(''tasting'')))', t);
    execute format('drop policy if exists %1$s_update on sensory.%1$I', t);
    execute format('create policy %1$s_update on sensory.%1$I for update to authenticated using ((select public.can_edit(''tasting''))) with check ((select public.can_edit(''tasting'')))', t);
    execute format('drop policy if exists %1$s_delete on sensory.%1$I', t);
    execute format('create policy %1$s_delete on sensory.%1$I for delete to authenticated using ((select public.can_delete(''tasting'')))', t);
    execute format('grant select, insert, update, delete on sensory.%I to authenticated', t);
  end loop;

  -- Ratings: managers read; writing only through save_rating().
  foreach t in array array['ratings', 'rating_aspects', 'rating_attributes', 'rating_aromas'] loop
    execute format('alter table sensory.%I enable row level security', t);
    execute format('drop policy if exists %1$s_select on sensory.%1$I', t);
    execute format('create policy %1$s_select on sensory.%1$I for select to authenticated using ((select public.can_edit(''tasting'')))', t);
    execute format('grant select on sensory.%I to authenticated', t);
  end loop;
end;
$do$;

-- A manager can only leave a rating out, not change it.
drop policy if exists ratings_update on sensory.ratings;
create policy ratings_update on sensory.ratings for update to authenticated
  using ((select public.can_edit('tasting'))) with check ((select public.can_edit('tasting')));
grant update (is_excluded) on sensory.ratings to authenticated;

alter table sensory.attributes enable row level security;
drop policy if exists attributes_select on sensory.attributes;
create policy attributes_select on sensory.attributes for select to authenticated using ((select public.can_view('tasting')));
grant select on sensory.attributes to authenticated;
grant all on all tables in schema sensory to service_role;

-- ---------------------------------------------------------------- functions
create or replace function sensory.beer_name(p_recipe_id bigint)
returns text language sql stable set search_path = '' as $$
  select coalesce(nullif(btrim(tp.display_name), ''), p.name, r.name)
  from public.recipes r
  left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
  left join public.recipe_default_products dp on dp.recipe_group_id = r.recipe_group_id
  left join public.products p on p.id = dp.product_id
  where r.id = p_recipe_id;
$$;

create or replace function sensory.is_test_open(p_test sensory.tests)
returns boolean language sql stable set search_path = '' as $$
  select p_test.closed_at is null
     and (now() at time zone 'Europe/Amsterdam')::date between p_test.opens_on and p_test.closes_on;
$$;

-- The rating as the pages use it.
create or replace function sensory.rating_json(p_rating_id bigint)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', r.id, 'submitted_at', r.submitted_at, 'is_excluded', r.is_excluded,
    'aspects', coalesce((select jsonb_object_agg(a.aspect, jsonb_build_object('is_true_to_brand', a.is_true_to_brand, 'score', a.score, 'comment', a.comment))
                         from sensory.rating_aspects a where a.rating_id = r.id), '{}'::jsonb),
    'attributes', coalesce((select jsonb_object_agg(a.attribute_code, a.level) from sensory.rating_attributes a where a.rating_id = r.id), '{}'::jsonb),
    'aromas', coalesce((select jsonb_agg(jsonb_build_object('aroma_id', a.aroma_id, 'name', coalesce(l.name, a.custom_name)) order by a.id)
                        from sensory.rating_aromas a left join sensory.aromas l on l.id = a.aroma_id where a.rating_id = r.id), '[]'::jsonb))
  from sensory.ratings r where r.id = p_rating_id;
$$;

-- What a taster sees. Open tests, or (p_closed) the closed ones they rated.
-- A blind test hides what the beer is until it is closed; the number on a
-- trial sample stays, to match the glass with the screen.
create or replace function sensory.my_tests(p_closed boolean default false)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
begin
  if not public.can_view('tasting') then raise exception 'No access to tastings.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', t.id, 'name', t.name, 'program', pr.name, 'opens_on', t.opens_on, 'closes_on', t.closes_on, 'is_blind', t.is_blind,
        'samples', s.samples) order by t.closes_on desc, t.id desc)
    from sensory.tests t
    join sensory.programs pr on pr.id = t.program_id
    cross join lateral (
      select jsonb_agg(
          jsonb_build_object('id', x.id, 'test_type', x.test_type, 'number', x.number, 'sample_code', x.sample_code, 'rating', sensory.rating_json(x.rating_id))
          || case when t.is_blind and not p_closed then '{}'::jsonb else jsonb_build_object(
            'beer_name', sensory.beer_name(x.recipe), 'batch_number', x.batch_number, 'tank_code', x.tank_code,
            'package_format', x.package_format, 'filled_on', x.filled_on,
            'image_path', x.image_path,
            'target', case when x.test_type = 'true_to_brand' then
              jsonb_build_object('visual', x.visual, 'aroma', x.aroma, 'taste', x.taste, 'mouthfeel', x.mouthfeel) end) end
          order by x.number) as samples,
        count(x.submitted_at) as submitted
      from (
        select sa.*, row_number() over (order by sa.sort_order, sa.id) as number, b.batch_number, tk.code as tank_code,
          r.id as recipe, tp.image_path, tp.visual, tp.aroma, tp.taste, tp.mouthfeel, ra.id as rating_id, ra.submitted_at
        from sensory.samples sa
        left join public.batches b on b.id = sa.batch_id
        left join public.tanks tk on tk.id = sa.tank_id
        join public.recipes r on r.id = coalesce(sa.recipe_id, b.recipe_id)
        left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
        left join sensory.ratings ra on ra.sample_id = sa.id and ra.user_id = auth.uid()
        where sa.test_id = t.id
      ) x
    ) s
    where s.samples is not null
      and case when p_closed
        then s.submitted > 0 and not sensory.is_test_open(t) and t.closes_on > current_date - 366
        else sensory.is_test_open(t) end
  ), '[]'::jsonb);
end;
$$;

-- Saves the caller's own rating, whole (what is not sent is removed). Draft
-- until p_submit; a submitted rating stays submitted and must stay complete.
create or replace function sensory.save_rating(p_sample_id bigint, p_rating jsonb, p_submit boolean default false)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_user uuid := auth.uid();
  v_type text;
  v_open boolean;
  v_id bigint;
  v_submitted timestamptz;
begin
  if not public.can_view('tasting') then raise exception 'No access to tastings.' using errcode = '42501'; end if;
  select s.test_type, sensory.is_test_open(t) into v_type, v_open
  from sensory.samples s join sensory.tests t on t.id = s.test_id where s.id = p_sample_id;
  if v_type is null then raise exception 'This sample is no longer in the test.'; end if;
  if not v_open then raise exception 'This test is closed.'; end if;

  insert into sensory.ratings as r (sample_id, user_id, submitted_at)
  values (p_sample_id, v_user, case when p_submit then now() end)
  on conflict (sample_id, user_id) do update set submitted_at = coalesce(r.submitted_at, excluded.submitted_at)
  returning id, submitted_at into v_id, v_submitted;

  delete from sensory.rating_aspects where rating_id = v_id;
  delete from sensory.rating_attributes where rating_id = v_id;
  delete from sensory.rating_aromas where rating_id = v_id;

  insert into sensory.rating_aspects (rating_id, aspect, is_true_to_brand, score, comment)
  select v_id, a.key,
    case when v_type = 'true_to_brand' then (a.value ->> 'is_true_to_brand')::boolean end,
    case when v_type <> 'description' then (a.value ->> 'score')::smallint end,
    left(nullif(btrim(a.value ->> 'comment'), ''), 4000)
  from jsonb_each(coalesce(p_rating -> 'aspects', '{}'::jsonb)) a
  where v_type = 'true_to_brand' or a.key = 'overall';

  if v_type = 'description' then
    insert into sensory.rating_attributes (rating_id, attribute_code, level)
    select v_id, a.key, a.value::smallint from jsonb_each_text(coalesce(p_rating -> 'attributes', '{}'::jsonb)) a;
    if exists (select 1 from sensory.rating_attributes ra join sensory.attributes at on at.code = ra.attribute_code
               where ra.rating_id = v_id and not (case when at.levels is null then ra.level between 2 and 40
                                                       else ra.level between 1 and cardinality(at.levels) end)) then
      raise exception 'A slider has a value outside its scale.';
    end if;
    insert into sensory.rating_aromas (rating_id, aroma_id, custom_name)
    select v_id, (a.value ->> 'aroma_id')::bigint,
      case when a.value ->> 'aroma_id' is null then left(btrim(a.value ->> 'name'), 60) end
    from jsonb_array_elements(coalesce(p_rating -> 'aromas', '[]'::jsonb)) with ordinality a(value, ord)
    order by a.ord;
  end if;

  if v_submitted is not null then
    if v_type = 'true_to_brand' and (select count(*) from sensory.rating_aspects where rating_id = v_id and is_true_to_brand is not null) < 5 then
      raise exception 'Answer yes or no for all five parts first.';
    elsif v_type = 'hedonic' and not exists (select 1 from sensory.rating_aspects where rating_id = v_id and score is not null) then
      raise exception 'Choose a score first.';
    elsif v_type = 'description' and not exists (select 1 from sensory.rating_attributes where rating_id = v_id)
      and not exists (select 1 from sensory.rating_aromas where rating_id = v_id) then
      raise exception 'Rate at least one attribute or add an aroma first.';
    end if;
  end if;
  return sensory.rating_json(v_id);
end;
$$;

-- Creates a test, or changes one (p_test.id), and adds samples, in one go.
create or replace function sensory.save_test(p_test jsonb, p_samples jsonb default '[]'::jsonb)
returns bigint language plpgsql set search_path = '' as $$
declare
  v_id bigint := (p_test ->> 'id')::bigint;
begin
  if not public.can_edit('tasting') then raise exception 'No right to manage tests.' using errcode = '42501'; end if;
  if v_id is null then
    insert into sensory.tests (program_id, name, opens_on, closes_on, is_blind)
    values ((p_test ->> 'program_id')::bigint, btrim(p_test ->> 'name'), (p_test ->> 'opens_on')::date, (p_test ->> 'closes_on')::date,
            coalesce((p_test ->> 'is_blind')::boolean, false))
    returning id into v_id;
  else
    update sensory.tests set name = btrim(p_test ->> 'name'), opens_on = (p_test ->> 'opens_on')::date,
      closes_on = (p_test ->> 'closes_on')::date, is_blind = coalesce((p_test ->> 'is_blind')::boolean, false)
    where id = v_id;
    if not found then raise exception 'This test no longer exists.'; end if;
  end if;

  insert into sensory.samples (test_id, test_type, batch_id, tank_id, package_format, filled_on, recipe_id, sample_code, sort_order)
  select v_id, s.value ->> 'test_type', (s.value ->> 'batch_id')::bigint, (s.value ->> 'tank_id')::bigint, s.value ->> 'package_format',
    (s.value ->> 'filled_on')::date, (s.value ->> 'recipe_id')::bigint, nullif(btrim(s.value ->> 'sample_code'), ''),
    s.ord::integer + coalesce((select max(sort_order) from sensory.samples where test_id = v_id), 0)
  from jsonb_array_elements(p_samples) with ordinality s(value, ord);

  if not exists (select 1 from sensory.samples where test_id = v_id) then raise exception 'Choose at least one sample.'; end if;
  if exists (select 1 from sensory.tests t join sensory.samples s on s.test_id = t.id
             where t.id = v_id and t.is_blind and s.test_type = 'true_to_brand') then
    raise exception 'A True to Brand test cannot be blind: the target shows which beer it is.';
  end if;
  return v_id;
end;
$$;

-- All submitted ratings of a test, for the managers (RLS: edit right).
create or replace function sensory.test_results(p_test_id bigint)
returns jsonb language plpgsql stable set search_path = '' as $$
begin
  if not public.can_edit('tasting') then raise exception 'No right to see the results.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', s.id, 'test_type', s.test_type, 'recipe_id', r.id, 'recipe_group_id', r.recipe_group_id, 'beer_name', sensory.beer_name(r.id),
        'batch_number', b.batch_number, 'tank_code', tk.code, 'package_format', s.package_format, 'filled_on', s.filled_on,
        'sample_code', s.sample_code, 'image_path', tp.image_path,
        'drafts', (select count(*) from sensory.ratings ra where ra.sample_id = s.id and ra.submitted_at is null),
        'ratings', coalesce((select jsonb_agg(sensory.rating_json(ra.id) || jsonb_build_object('user_name', u.name) order by ra.submitted_at)
                             from sensory.ratings ra join public.users u on u.id = ra.user_id
                             where ra.sample_id = s.id and ra.submitted_at is not null), '[]'::jsonb))
      order by s.sort_order, s.id)
    from sensory.samples s
    left join public.batches b on b.id = s.batch_id
    left join public.tanks tk on tk.id = s.tank_id
    join public.recipes r on r.id = coalesce(s.recipe_id, b.recipe_id)
    left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
    where s.test_id = p_test_id), '[]'::jsonb);
end;
$$;

revoke execute on all functions in schema sensory from public, anon;
grant execute on all functions in schema sensory to authenticated, service_role;

-- -------------------------------------------------------------- read views
-- What can be tasted: each batch + HBT + package filled into bottles or cans, per week.
create or replace view sensory.filled_samples with (security_invoker = true) as
select date_trunc('week', fs.filling_date)::date as week_start,
  fs.batch_id, b.batch_number, h.tank_id, tk.code as tank_code, fs.package_format,
  min(fs.filling_date) as filled_on, max(fs.filling_date) as last_filled_on,
  b.recipe_id, r.recipe_group_id, sensory.beer_name(b.recipe_id) as beer_name,
  coalesce(tp.is_core, false) as is_core, tp.image_path,
  (nullif(btrim(tp.visual), '') is not null and nullif(btrim(tp.aroma), '') is not null
    and nullif(btrim(tp.taste), '') is not null and nullif(btrim(tp.mouthfeel), '') is not null) as has_target,
  (select array_agg(distinct t.name) from sensory.samples s join sensory.tests t on t.id = s.test_id
   where s.batch_id = fs.batch_id and s.tank_id is not distinct from h.tank_id and s.package_format = fs.package_format) as test_names
from public.filling_sessions fs
join public.batches b on b.id = fs.batch_id
join public.recipes r on r.id = b.recipe_id
left join public.batch_hbts h on h.id = fs.batch_hbt_id
left join public.tanks tk on tk.id = h.tank_id
left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
where fs.package_format in ('bottle', 'can') and fs.filling_date is not null
group by 1, fs.batch_id, b.batch_number, h.tank_id, tk.code, fs.package_format, b.recipe_id, r.recipe_group_id,
  tp.is_core, tp.image_path, tp.visual, tp.aroma, tp.taste, tp.mouthfeel;

-- Taste profile per active recipe (one active version per recipe).
create or replace view sensory.recipe_profiles with (security_invoker = true) as
select r.id, r.recipe_group_id, r.name as recipe_name, r.beer_style, sensory.beer_name(r.id) as beer_name,
  tp.display_name, coalesce(tp.is_core, false) as is_core, tp.visual, tp.aroma, tp.taste, tp.mouthfeel, tp.image_path,
  r.flavor_description
from public.recipes r
left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
where r.status = 'active';

grant select on sensory.filled_samples, sensory.recipe_profiles to authenticated, service_role;

-- ----------------------------------------------------- pictures of the beers
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('tasting-images', 'tasting-images', false, 2097152, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do nothing;

drop policy if exists tasting_images_select on storage.objects;
create policy tasting_images_select on storage.objects for select to authenticated
  using (bucket_id = 'tasting-images' and (select public.can_view('tasting')));
drop policy if exists tasting_images_insert on storage.objects;
create policy tasting_images_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'tasting-images' and (select public.can_edit('tasting')));
drop policy if exists tasting_images_delete on storage.objects;
create policy tasting_images_delete on storage.objects for delete to authenticated
  using (bucket_id = 'tasting-images' and (select public.can_delete('tasting')));
