-- Company-Claude connector reads the tasting panel app (schema sensory)
-- (Jaap, 29-12-2026). claude_reader (BYPASSRLS, read-only) had no usage on
-- the schema, so tests, samples, ratings and the result views were out of
-- reach. People data stays closed: on sensory.ratings the columns user_id
-- and taster_name are not granted (column-level SELECT on the other
-- columns). Only the two plain lookup functions the views call are granted;
-- the app functions (my_tests, save_rating, test_results, attendance, ...)
-- check app rights and stay closed.
-- A new sensory table is not readable until it is granted here explicitly.

grant usage on schema sensory to claude_reader;

do $$
declare
  r record;
begin
  for r in
    select c.relname
    from pg_class c join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'sensory' and c.relkind in ('r', 'v', 'm', 'p') and c.relname <> 'ratings'
  loop
    execute format('grant select on sensory.%I to claude_reader', r.relname);
  end loop;
end;
$$;

-- ratings: everything except who tasted (user_id, taster_name)
do $$
declare
  v_cols text;
begin
  select string_agg(quote_ident(a.attname), ', ' order by a.attnum) into v_cols
  from pg_attribute a
  where a.attrelid = 'sensory.ratings'::regclass and a.attnum > 0 and not a.attisdropped
    and a.attname not in ('user_id', 'taster_name');
  execute format('revoke select on sensory.ratings from claude_reader');
  execute format('grant select (%s) on sensory.ratings to claude_reader', v_cols);
end;
$$;

grant execute on function sensory.beer_name(bigint) to claude_reader;
grant execute on function sensory.is_test_open(sensory.tests) to claude_reader;
