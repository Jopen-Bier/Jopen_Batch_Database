-- Sensory: delete tests, and import old results from DraughtLab (Jaap, 28-12-2026).
-- - Right "Delete tests" (module tasting_deletion): a test with its ratings.
--   Only admins now (is_admin() passes every check); a role gets it with a tick
--   in rollen.html. A test without ratings can still be deleted by every
--   manager.
-- - ratings.taster_name: who tasted, for people without an account (guests, old
--   colleagues). A rating has a user or a name, never both.
-- - samples.source_ref: id in DraughtLab, so an import never adds a beer twice.
-- - import_test(): one test with samples and ratings, admin only. The data comes
--   from a file in the page; nothing of it is in this repository.
-- Additive: no existing row changes.

insert into public.permission_modules (module_key, name, sort_order)
values ('tasting_deletion', 'Delete tests', 18)
on conflict (module_key) do nothing;

alter table sensory.ratings add column if not exists taster_name text;
alter table sensory.ratings alter column user_id drop not null;
alter table sensory.ratings drop constraint if exists ratings_taster_check;
alter table sensory.ratings add constraint ratings_taster_check
  check ((user_id is null) <> (btrim(coalesce(taster_name, '')) = ''));
create unique index if not exists ratings_sample_taster_key on sensory.ratings (sample_id, lower(btrim(taster_name))) where taster_name is not null;
comment on column sensory.ratings.taster_name is 'Taster without an account (imported results); empty when user_id is filled.';

alter table sensory.samples add column if not exists source_ref text;
create unique index if not exists samples_source_ref_key on sensory.samples (source_ref) where source_ref is not null;
comment on column sensory.samples.source_ref is 'Test id in DraughtLab, for imported samples.';

-- ------------------------------------------------------------------- delete
-- Definer: nobody has delete rights on ratings.
create or replace function sensory.delete_test(p_test_id bigint)
returns void language plpgsql security definer set search_path = '' as $$
begin
  if not public.can_delete('tasting_deletion') then
    raise exception 'No right to delete a test with ratings.' using errcode = '42501';
  end if;
  delete from sensory.ratings where sample_id in (select id from sensory.samples where test_id = p_test_id);
  delete from sensory.tests where id = p_test_id;
  if not found then raise exception 'This test no longer exists.'; end if;
end;
$$;
revoke execute on function sensory.delete_test(bigint) from public, anon;
grant execute on function sensory.delete_test(bigint) to authenticated, service_role;

-- ------------------------------------------------------------------- import
-- p_test: { name, program, opens_on, closes_on, samples: [{ ref, test_type,
--   batch, tank, package_format, filled_on, recipe_id, sample_code, ratings: [{
--   email, name, at (Amsterdam time), is_excluded, aspects, attributes, aromas }] }] }
-- Returns 'imported', or 'skipped' when a beer of this test is already there.
create or replace function sensory.import_test(p_test jsonb)
returns text language plpgsql security definer set search_path = '' as $$
declare
  v_test bigint;
  v_sample bigint;
  v_rating bigint;
  v_program bigint;
  v_batch bigint;
  v_tank bigint;
  v_user uuid;
  s jsonb;
  r jsonb;
  v_order integer := 0;
begin
  if not public.is_admin() then raise exception 'Only an admin can import tests.' using errcode = '42501'; end if;
  if exists (select 1 from sensory.samples x where x.source_ref in (select e ->> 'ref' from jsonb_array_elements(p_test -> 'samples') e)) then
    return 'skipped';
  end if;
  select id into v_program from sensory.programs where lower(btrim(name)) = lower(btrim(p_test ->> 'program'));
  if v_program is null then raise exception 'Program "%" does not exist.', p_test ->> 'program'; end if;

  -- Old results: closed, also when the last day is still to come.
  insert into sensory.tests (program_id, name, opens_on, closes_on, closed_at)
  values (v_program, p_test ->> 'name', (p_test ->> 'opens_on')::date, (p_test ->> 'closes_on')::date,
    case when (p_test ->> 'closes_on')::date >= (now() at time zone 'Europe/Amsterdam')::date then now() end)
  returning id into v_test;

  for s in select value from jsonb_array_elements(p_test -> 'samples') loop
    v_order := v_order + 10;
    v_batch := null;
    v_tank := null;
    if s ->> 'batch' is not null then
      select id into v_batch from public.batches where batch_number = s ->> 'batch';
      if v_batch is null then raise exception 'Batch % does not exist.', s ->> 'batch'; end if;
    end if;
    if s ->> 'tank' is not null then
      select id into v_tank from public.tanks where code = s ->> 'tank';
      if v_tank is null then raise exception 'Tank % does not exist.', s ->> 'tank'; end if;
    end if;
    insert into sensory.samples (test_id, test_type, batch_id, tank_id, package_format, filled_on, recipe_id, sample_code, sort_order, source_ref)
    values (v_test, s ->> 'test_type', v_batch, v_tank, s ->> 'package_format', (s ->> 'filled_on')::date,
      (s ->> 'recipe_id')::bigint, s ->> 'sample_code', v_order, s ->> 'ref')
    returning id into v_sample;

    for r in select value from jsonb_array_elements(s -> 'ratings') loop
      v_user := null;
      select u.id into v_user from auth.users a join public.users u on u.id = a.id where lower(a.email) = lower(r ->> 'email');
      insert into sensory.ratings (sample_id, user_id, taster_name, submitted_at, is_excluded)
      values (v_sample, v_user, case when v_user is null then btrim(r ->> 'name') end,
        (r ->> 'at')::timestamp at time zone 'Europe/Amsterdam', coalesce((r ->> 'is_excluded')::boolean, false))
      returning id into v_rating;
      insert into sensory.rating_aspects (rating_id, aspect, is_true_to_brand, score, comment)
      select v_rating, a.key, (a.value ->> 'is_true_to_brand')::boolean, (a.value ->> 'score')::smallint, nullif(btrim(a.value ->> 'comment'), '')
      from jsonb_each(coalesce(r -> 'aspects', '{}'::jsonb)) a;
      insert into sensory.rating_attributes (rating_id, attribute_code, level)
      select v_rating, a.key, a.value::smallint from jsonb_each_text(coalesce(r -> 'attributes', '{}'::jsonb)) a;
      insert into sensory.rating_aromas (rating_id, aroma_id, custom_name)
      select v_rating, l.id, case when l.id is null then left(btrim(a.name), 60) end
      from (select distinct on (lower(btrim(value))) value as name, ord
            from jsonb_array_elements_text(coalesce(r -> 'aromas', '[]'::jsonb)) with ordinality e(value, ord)
            order by lower(btrim(value)), ord) a
      left join sensory.aromas l on lower(btrim(l.name)) = lower(btrim(a.name))
      order by a.ord;
    end loop;
  end loop;
  return 'imported';
end;
$$;
revoke execute on function sensory.import_test(jsonb) from public, anon;
grant execute on function sensory.import_test(jsonb) to authenticated, service_role;

-- ------------------------------------- results and attendance: taster_name too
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
        'ratings', coalesce((select jsonb_agg(sensory.rating_json(ra.id) || jsonb_build_object('user_name', coalesce(u.name, ra.taster_name)) order by ra.submitted_at)
                             from sensory.ratings ra left join public.users u on u.id = ra.user_id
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

create or replace function sensory.attendance(p_from date, p_to date)
returns jsonb language plpgsql stable set search_path = '' as $$
begin
  if not public.can_edit('tasting') then raise exception 'No right to see the attendance.' using errcode = '42501'; end if;
  return (
    with done as (
      select s.test_id, ra.sample_id, ra.user_id, lower(btrim(ra.taster_name)) as guest, btrim(ra.taster_name) as taster_name
      from sensory.tests t
      join sensory.samples s on s.test_id = t.id
      join sensory.ratings ra on ra.sample_id = s.id and ra.submitted_at is not null
      where (p_from is null or t.opens_on >= p_from) and (p_to is null or t.opens_on <= p_to)
    ), person as (
      select user_id, min(taster_name) as taster_name, count(distinct test_id) as tests, count(*) as samples from done group by user_id, guest
    )
    select jsonb_build_object(
      'tests', (select count(distinct test_id) from done),
      'samples', (select count(*) from sensory.samples s where s.test_id in (select test_id from done)),
      'people', coalesce((select jsonb_agg(jsonb_build_object('name', coalesce(u.name, p.taster_name), 'tests', coalesce(p.tests, 0), 'samples', coalesce(p.samples, 0)) order by coalesce(u.name, p.taster_name))
        from public.users u full join person p on p.user_id = u.id
        where p.tests is not null or u.is_active), '[]'::jsonb)));
end;
$$;
