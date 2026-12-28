-- Special functions of cellar action tags, editable in Settings (Jaap, 28-12-2026).
--
-- Some tags do more than tick off a plan step: Addition asks the plan step,
-- the lot and the dose; Transfer, Transport TT60 and Processing GLT open a
-- tank move; To barrels moves the batch to "On barrels"; Cooling asks the
-- temperature and starts lagering. Until now that was tied to the tag's
-- code in the app and the database. Now each tag has a special_function
-- (one of a fixed list, or none), chosen in Settings › Cellar action tags,
-- and the app and the database look at the function, not the code. Each
-- function is on at most one tag, so "the Addition tag" stays one tag.

alter table public.cellar_action_tags
  add column if not exists special_function text
    check (special_function in ('addition', 'transfer', 'transport', 'processing_glt', 'to_barrels', 'cooling'));

comment on column public.cellar_action_tags.special_function is
  'What the tag does besides ticking off a plan step (Settings › Cellar action tags): addition, transfer, transport, processing_glt, to_barrels, cooling; null = none. At most one tag per function.';

create unique index if not exists cellar_action_tags_special_function_key
  on public.cellar_action_tags (special_function) where special_function is not null;

-- The tags that have these functions today (by their code).
update public.cellar_action_tags
set special_function = code
where code in ('addition', 'transfer', 'transport', 'processing_glt', 'to_barrels', 'cooling')
  and special_function is null;

-- batch_stages: lagering starts at the first Cooling tag; "On barrels" from
-- the To barrels tag. Only these two expressions of the live view change;
-- the migration stops if the view no longer has them.
do $$
declare
  v_def text := pg_get_viewdef('public.batch_stages'::regclass, true);
  v_new text;
begin
  v_new := regexp_replace(v_def,
    $re$t\.code = ANY \(ARRAY\['cooling_16c'::text, 'cooling'::text\]\)$re$,
    $to$t.special_function = 'cooling'::text$to$);
  v_new := regexp_replace(v_new,
    $re$t\.code = 'to_barrels'::text$re$,
    $to$t.special_function = 'to_barrels'::text$to$);
  if v_new = v_def or v_new !~ $re$special_function = 'cooling'$re$ or v_new !~ $re$special_function = 'to_barrels'$re$ then
    raise exception 'batch_stages no longer has the expected tag checks; update this migration';
  end if;
  execute 'create or replace view public.batch_stages with (security_invoker = true) as ' || v_new;
end;
$$;

-- split_batch: the Transfer entry gets the tag with the Transfer function.
-- sync_batch_cellar_step_for_line: the Addition tag by its function.
-- Each function is rewritten from its live definition, changing only these
-- lookups; the migration stops if a lookup is not found.
do $$
declare
  v_fn regprocedure;
  v_def text;
  v_new text;
begin
  v_fn := 'public.split_batch'::regproc::regprocedure;
  v_def := pg_get_functiondef(v_fn);
  v_new := replace(v_def, $s$where t.code = 'transfer'$s$, $s$where t.special_function = 'transfer'$s$);
  if v_new = v_def then raise exception 'split_batch: Transfer tag lookup not found'; end if;
  execute v_new;

  v_fn := 'public.sync_batch_cellar_step_for_line(bigint)'::regprocedure;
  v_def := pg_get_functiondef(v_fn);
  v_new := replace(v_def, $s$(select id from public.cellar_action_tags where code = 'addition')$s$,
                          $s$(select id from public.cellar_action_tags where special_function = 'addition')$s$);
  v_new := replace(v_new, $s$and t.code = 'addition';$s$, $s$and t.special_function = 'addition';$s$);
  if v_new = v_def or v_new ~ $s$code = 'addition'$s$ then raise exception 'sync_batch_cellar_step_for_line: Addition tag lookups not found'; end if;
  execute v_new;
end;
$$;
