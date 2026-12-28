-- Sensory reports (Jaap, 28-12-2026): search in old tests, results per batch,
-- score tracker and attendance. Read-only; no tables change.
--
-- Both run with the rights of the user: tests, samples and ratings can only be
-- read with edit rights on 'tasting' (test managers). A taster gets nothing.

-- One row per sample, with the counted result (left-out ratings and drafts do
-- not count). Scalar subqueries: a page that asks only for the beer names does
-- not calculate the results.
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
          group by a.aspect) x), '{}'::jsonb) as aspects
from sensory.samples s
join sensory.tests t on t.id = s.test_id
join sensory.programs pr on pr.id = t.program_id
left join public.batches b on b.id = s.batch_id
left join public.tanks tk on tk.id = s.tank_id
join public.recipes r on r.id = coalesce(s.recipe_id, b.recipe_id)
left join public.breweries br on br.id = r.brewery_id;
comment on view sensory.sample_results is 'Tasting result per sample, for the reports and the search in tests. Only readable with edit rights on tasting.';
revoke all on sensory.sample_results from public, anon, authenticated;
grant select on sensory.sample_results to authenticated, service_role;

-- Who tasted: tests and samples per person, for tests that opened in the period
-- and have at least one rating. A left-out rating still counts as attended.
create or replace function sensory.attendance(p_from date, p_to date)
returns jsonb language plpgsql stable set search_path = '' as $$
begin
  if not public.can_edit('tasting') then raise exception 'No right to see the attendance.' using errcode = '42501'; end if;
  return (
    with done as (
      select s.test_id, ra.sample_id, ra.user_id
      from sensory.tests t
      join sensory.samples s on s.test_id = t.id
      join sensory.ratings ra on ra.sample_id = s.id and ra.submitted_at is not null
      where (p_from is null or t.opens_on >= p_from) and (p_to is null or t.opens_on <= p_to)
    ), person as (
      select user_id, count(distinct test_id) as tests, count(*) as samples from done group by user_id
    )
    select jsonb_build_object(
      'tests', (select count(distinct test_id) from done),
      'samples', (select count(*) from sensory.samples s where s.test_id in (select test_id from done)),
      'people', coalesce((select jsonb_agg(jsonb_build_object('name', u.name, 'tests', coalesce(p.tests, 0), 'samples', coalesce(p.samples, 0)) order by u.name)
        from public.users u left join person p on p.user_id = u.id
        where p.user_id is not null or u.is_active), '[]'::jsonb)));
end;
$$;
revoke execute on function sensory.attendance(date, date) from public, anon;
grant execute on function sensory.attendance(date, date) to authenticated, service_role;
