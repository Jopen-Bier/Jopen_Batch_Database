-- Description test: how strong is each aroma, 1 (barely noticeable) to 10
-- (very strong), and the figures for the spider diagram (Jaap, 29-12-2026).
-- Additive: older ratings and the DraughtLab import keep an empty intensity.
-- save_rating() and rating_json() only add the intensity; sample_results gets
-- one extra column at the end. Grants stay as they are.

alter table sensory.rating_aromas add column if not exists intensity smallint
  constraint rating_aromas_intensity_check check (intensity between 1 and 10);
comment on column sensory.rating_aromas.intensity is 'How strong, 1 to 10. Empty: tasted before the slider existed.';

create or replace function sensory.rating_json(p_rating_id bigint)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'id', r.id, 'submitted_at', r.submitted_at, 'is_excluded', r.is_excluded,
    'aspects', coalesce((select jsonb_object_agg(a.aspect, jsonb_build_object('is_true_to_brand', a.is_true_to_brand, 'score', a.score, 'comment', a.comment))
                         from sensory.rating_aspects a where a.rating_id = r.id), '{}'::jsonb),
    'attributes', coalesce((select jsonb_object_agg(a.attribute_code, a.level) from sensory.rating_attributes a where a.rating_id = r.id), '{}'::jsonb),
    'aromas', coalesce((select jsonb_agg(jsonb_build_object('aroma_id', a.aroma_id, 'name', coalesce(l.name, a.custom_name), 'intensity', a.intensity) order by a.id)
                        from sensory.rating_aromas a left join sensory.aromas l on l.id = a.aroma_id where a.rating_id = r.id), '[]'::jsonb))
  from sensory.ratings r where r.id = p_rating_id;
$$;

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
    insert into sensory.rating_aromas (rating_id, aroma_id, custom_name, intensity)
    select v_id, (a.value ->> 'aroma_id')::bigint,
      case when a.value ->> 'aroma_id' is null then left(btrim(a.value ->> 'name'), 60) end,
      (a.value ->> 'intensity')::smallint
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

create or replace view sensory.sample_results with (security_invoker = true) as
select s.id, s.test_id, t.name as test_name, t.program_id, pr.name as program_name, t.opens_on, t.closes_on,
  s.test_type, r.recipe_group_id, sensory.beer_name(r.id) as beer_name, br.name as brewery,
  (select tp.image_path from sensory.taste_profiles tp where tp.recipe_group_id = r.recipe_group_id) as image_path,
  s.batch_id, b.batch_number, tk.code as tank_code, s.package_format, s.filled_on, s.sample_code,
  (select count(*) from sensory.ratings ra where ra.sample_id = s.id and ra.submitted_at is not null and not ra.is_excluded) as tasters,
  (select count(*) from sensory.ratings ra where ra.sample_id = s.id and ra.submitted_at is not null and ra.is_excluded) as left_out,
  -- { aspect: { yes, answered, score_sum, score_count } }
  coalesce((select jsonb_object_agg(x.aspect, jsonb_build_object('yes', x.yes, 'answered', x.answered, 'score_sum', x.score_sum, 'score_count', x.score_count))
    from (select a.aspect, count(*) filter (where a.is_true_to_brand) as yes, count(a.is_true_to_brand) as answered,
            coalesce(sum(a.score), 0) as score_sum, count(a.score) as score_count
          from sensory.ratings ra join sensory.rating_aspects a on a.rating_id = ra.id
          where ra.sample_id = s.id and ra.submitted_at is not null and not ra.is_excluded
          group by a.aspect) x), '{}'::jsonb) as aspects,
  -- Description tests: { aromas: [{ name, named, scored, sum }], attributes: { code: { count, sum } } }
  case when s.test_type = 'description' then jsonb_build_object(
    'aromas', coalesce((select jsonb_agg(jsonb_build_object('name', x.name, 'named', x.named, 'scored', x.scored, 'sum', x.total) order by x.name)
      from (select coalesce(l.name, a.custom_name) as name, count(*) as named, count(a.intensity) as scored, coalesce(sum(a.intensity), 0) as total
            from sensory.ratings ra join sensory.rating_aromas a on a.rating_id = ra.id left join sensory.aromas l on l.id = a.aroma_id
            where ra.sample_id = s.id and ra.submitted_at is not null and not ra.is_excluded
            group by 1) x), '[]'::jsonb),
    'attributes', coalesce((select jsonb_object_agg(x.attribute_code, jsonb_build_object('count', x.n, 'sum', x.total))
      from (select a.attribute_code, count(*) as n, sum(a.level) as total
            from sensory.ratings ra join sensory.rating_attributes a on a.rating_id = ra.id
            where ra.sample_id = s.id and ra.submitted_at is not null and not ra.is_excluded
            group by a.attribute_code) x), '{}'::jsonb)) end as profile
from sensory.samples s
join sensory.tests t on t.id = s.test_id
join sensory.programs pr on pr.id = t.program_id
left join public.batches b on b.id = s.batch_id
left join public.tanks tk on tk.id = s.tank_id
join public.recipes r on r.id = coalesce(s.recipe_id, b.recipe_id)
left join public.breweries br on br.id = r.brewery_id;
