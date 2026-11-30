-- Natural Almond Flavouring (672): confirmed by Jaap, no allergen.
-- Declaration as proposed in the review of 25 Nov 2026. Only while still unassessed.
with t as (
  select id, version_major, version_minor, ingredient_declaration as old_declaration
  from public.ingredients
  where id = 672 and status = 'active' and version_status = 'current' and allergens is null
), u as (
  update public.ingredients i
  set allergens = '[]'::jsonb, ingredient_declaration = 'Natural Almond Flavouring',
      version_minor = t.version_minor + 1,
      updated_by = (select id from public.users where name = 'Jaap Litjens')
  from t where i.id = t.id
  returning i.id
)
insert into public.ingredient_revisions (ingredient_id, version_major, version_minor, date, changed_by_name, change_description, user_id)
select t.id, t.version_major, t.version_minor + 1, date '2026-11-30', 'Jaap Litjens',
  'From supplier specification (review 25 Nov 2026): allergens none; declaration "Natural Almond Flavouring"',
  (select id from public.users where name = 'Jaap Litjens')
from t join u on u.id = t.id;
