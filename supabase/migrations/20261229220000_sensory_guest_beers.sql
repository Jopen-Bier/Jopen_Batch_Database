-- Taste a beer we did not brew (Jaap, 29-12-2026): a sample can now also be a
-- free text, brewery and beer, instead of a batch or a recipe.
-- Existing samples do not change: the check on where a sample comes from only
-- gets a third possibility. No taste profile, so not for True to Brand.
-- The functions and the view below only read the new name (left join on
-- recipes); rights stay as they are.

alter table sensory.samples add column if not exists guest_brewery text;
alter table sensory.samples add column if not exists guest_beer text;
alter table sensory.samples add column if not exists guest_name text
  generated always as (coalesce(guest_brewery || ' // ', '') || guest_beer) stored;
comment on column sensory.samples.guest_beer is 'A beer we did not brew: no batch and no recipe.';
comment on column sensory.samples.guest_name is 'Brewery // Beer, as beer_name() gives it for our own beers. Empty for our own beers.';

alter table sensory.samples drop constraint if exists samples_origin_check;
alter table sensory.samples add constraint samples_origin_check check (
  case when guest_beer is not null then btrim(guest_beer) <> '' and batch_id is null and recipe_id is null and test_type <> 'true_to_brand'
    else guest_brewery is null and ((batch_id is not null and recipe_id is null)
      or (batch_id is null and recipe_id is not null and btrim(coalesce(sample_code, '')) <> '')) end);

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
            'beer_name', coalesce(x.guest_name, sensory.beer_name(x.recipe)), 'is_guest', x.guest_name is not null, 'batch_number', x.batch_number, 'tank_code', x.tank_code,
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
        left join public.recipes r on r.id = coalesce(sa.recipe_id, b.recipe_id)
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

  insert into sensory.samples (test_id, test_type, batch_id, tank_id, package_format, filled_on, recipe_id, sample_code, guest_brewery, guest_beer, sort_order)
  select v_id, s.value ->> 'test_type', (s.value ->> 'batch_id')::bigint, (s.value ->> 'tank_id')::bigint, s.value ->> 'package_format',
    (s.value ->> 'filled_on')::date, (s.value ->> 'recipe_id')::bigint, nullif(btrim(s.value ->> 'sample_code'), ''),
    left(nullif(btrim(s.value ->> 'guest_brewery'), ''), 80), left(nullif(btrim(s.value ->> 'guest_beer'), ''), 80),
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

create or replace function sensory.test_results(p_test_id bigint)
returns jsonb language plpgsql stable set search_path = '' as $$
begin
  if not public.can_edit('tasting') then raise exception 'No right to see the results.' using errcode = '42501'; end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
        'id', s.id, 'test_type', s.test_type, 'recipe_id', r.id, 'recipe_group_id', r.recipe_group_id, 'beer_name', coalesce(s.guest_name, sensory.beer_name(r.id)), 'is_guest', s.guest_name is not null,
        'batch_number', b.batch_number, 'tank_code', tk.code, 'package_format', s.package_format, 'filled_on', s.filled_on,
        'sample_code', s.sample_code, 'image_path', tp.image_path,
        'drafts', (select count(*) from sensory.ratings ra where ra.sample_id = s.id and ra.submitted_at is null),
        'ratings', coalesce((select jsonb_agg(sensory.rating_json(ra.id) || jsonb_build_object('user_name', coalesce(u.name, ra.taster_name)) order by ra.submitted_at)
                             from sensory.ratings ra left join public.users u on u.id = ra.user_id
                             where ra.sample_id = s.id and ra.submitted_at is not null), '[]'::jsonb))
      order by s.sort_order, s.id)
    from sensory.samples s
    left join public.batches b on b.id = s.batch_id
    left join public.tanks tk on tk.id = s.tank_id
    left join public.recipes r on r.id = coalesce(s.recipe_id, b.recipe_id)
    left join sensory.taste_profiles tp on tp.recipe_group_id = r.recipe_group_id
    where s.test_id = p_test_id), '[]'::jsonb);
end;
$$;

create or replace view sensory.sample_results with (security_invoker = true) as
select s.id, s.test_id, t.name as test_name, t.program_id, pr.name as program_name, t.opens_on, t.closes_on,
  s.test_type, r.recipe_group_id, coalesce(s.guest_name, sensory.beer_name(r.id)) as beer_name, coalesce(s.guest_brewery, br.name) as brewery,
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
            group by a.attribute_code) x), '{}'::jsonb)) end as profile,
  s.guest_name is not null as is_guest
from sensory.samples s
join sensory.tests t on t.id = s.test_id
join sensory.programs pr on pr.id = t.program_id
left join public.batches b on b.id = s.batch_id
left join public.tanks tk on tk.id = s.tank_id
left join public.recipes r on r.id = coalesce(s.recipe_id, b.recipe_id)
left join public.breweries br on br.id = r.brewery_id;
