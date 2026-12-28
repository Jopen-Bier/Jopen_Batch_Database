-- Lab module, step 3: samples, results and lab requests (Jaap / Quality, 28-12-2026).
-- Manual input only: Lab adds every sample by hand. Booking samples from the
-- Cellar tags or the Processing "Samples taken?" button comes later
-- (source 'cellar' / 'processing' are not allowed yet).
--
-- * lab_sample_types: beer now; CIP, water, swabs ... later, each with its
--   own analyses (lab_sample_type_parameters). Only beer has a stage and is
--   judged against the spec bible.
-- * lab_samples: one sample of a batch (or of a place, e.g. a filler) at a
--   stage, optionally with its tank, HBT, filling session and package.
-- * lab_results: one value per parameter of a sample. On insert the limits
--   are resolved with lab_spec_limits() and copied onto the result, so a
--   later rule or recipe change never rewrites an old verdict. The verdict is
--   always computed by lab_judge() from the stored limits (CL = warning,
--   TL = out of spec).
-- * lab_requests: Lab asks for a sample of a batch. The operator can only
--   mark it "sample taken" (lab_request_taken), which registers the sample
--   with the analyses asked for; only Lab cancels.
-- New permission module 'lab' (admin only until roles are ticked in Role
-- management). Who can see results: lab viewers and batch viewers (batch
-- report, Active batches).

begin;

insert into public.permission_modules (module_key, name, sort_order)
values ('lab', 'Lab', 18)
on conflict (module_key) do nothing;

-- Rights at the start (Jaap, 28-12): QA (and admin) edit, every other role
-- views. Changed later in Role management.
insert into public.role_permissions (role_id, module_key, can_view, can_edit, can_delete)
select r.id, 'lab', true, m.manages, m.manages
from public.roles r
cross join lateral (select r.name in ('admin', 'QA') as manages) m
on conflict do nothing;

-- 1. Lab requests --------------------------------------------------------

create table public.lab_requests (
  id bigint generated always as identity primary key,
  batch_id bigint not null references public.batches(id),
  stage text not null check (stage in ('cellar', 'processing', 'hbt', 'end_product')),
  tank_id bigint references public.tanks(id),
  batch_hbt_id bigint references public.batch_hbts(id),
  package_type text check (package_type in ('bottle', 'can', 'keg')),
  sample_point text,
  reason text,
  due_at timestamptz,
  status text not null default 'open' check (status in ('open', 'taken', 'cancelled')),
  taken_at timestamptz,
  taken_by uuid references public.users(id),
  cancelled_at timestamptz,
  cancelled_by uuid references public.users(id),
  cancel_reason text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references public.users(id),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  check ((status = 'taken') = (taken_at is not null and taken_by is not null)),
  check ((status = 'cancelled') = (cancelled_at is not null and cancelled_by is not null))
);
create index lab_requests_open_idx on public.lab_requests (batch_id) where status = 'open';
comment on table public.lab_requests is
  'Lab asks for a sample of a batch. Shown on Active batches; marking it taken registers the sample (lab_samples.lab_request_id).';

create table public.lab_request_parameters (
  request_id bigint not null references public.lab_requests(id) on delete cascade,
  parameter_id bigint not null references public.lab_parameters(id),
  primary key (request_id, parameter_id)
);
comment on table public.lab_request_parameters is 'Analyses asked for in a lab request.';

-- 2. Samples -------------------------------------------------------------

-- What kind of sample: beer now; CIP, water, swabs ... later, each with its
-- own analyses (lab_sample_type_parameters). Only beer has a stage, and only
-- beer results are judged against the spec bible.
create table public.lab_sample_types (
  code text primary key check (code ~ '^[a-z0-9_]+$'),
  name text not null check (btrim(name) <> ''),
  sort_order integer not null default 0,
  is_active boolean not null default true
);
comment on table public.lab_sample_types is
  'Kinds of lab sample (beer; later CIP, water, swabs ...), each with its own analyses.';

create table public.lab_sample_type_parameters (
  sample_type text not null references public.lab_sample_types(code) on update cascade,
  parameter_id bigint not null references public.lab_parameters(id),
  primary key (sample_type, parameter_id)
);
comment on table public.lab_sample_type_parameters is 'The analyses that can be done on a sample type.';

insert into public.lab_sample_types (code, name, sort_order) values ('beer', 'Beer', 10);
insert into public.lab_sample_type_parameters (sample_type, parameter_id)
select 'beer', id from public.lab_parameters;

create table public.lab_samples (
  id bigint generated always as identity primary key,
  sample_type text not null default 'beer' references public.lab_sample_types(code) on update cascade,
  batch_id bigint references public.batches(id),
  stage text check (stage in ('cellar', 'processing', 'hbt', 'end_product')),
  tank_id bigint references public.tanks(id),
  batch_hbt_id bigint references public.batch_hbts(id),
  filling_session_id bigint references public.filling_sessions(id),
  package_type text check (package_type in ('bottle', 'can', 'keg')),
  location_note text,
  sampled_at timestamptz not null default now(),
  lab_request_id bigint unique references public.lab_requests(id),
  source text not null default 'manual' check (source in ('manual', 'request', 'import')),
  -- Imports: the key of the source row (e.g. the Excel Metingen row), so a
  -- second import of the same file skips what is already in.
  import_ref text unique,
  comment text,
  created_at timestamptz not null default now(),
  created_by uuid default auth.uid() references public.users(id),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  check (batch_id is not null or btrim(coalesce(location_note, '')) <> ''),
  check ((sample_type = 'beer') = (stage is not null)),
  check ((source = 'request') = (lab_request_id is not null)),
  check ((source = 'import') = (import_ref is not null))
);
create index lab_samples_batch_idx on public.lab_samples (batch_id, sampled_at);
create index lab_samples_sampled_at_idx on public.lab_samples (sampled_at);
comment on table public.lab_samples is
  'A lab sample: beer of a batch (or a place) at a stage, or another sample_type. Added by hand for now.';
comment on column public.lab_samples.location_note is
  'Where the sample came from when it is not a batch tank, or extra detail (e.g. "Can 33 cl, start of filling").';

-- 3. Results -------------------------------------------------------------

create table public.lab_results (
  id bigint generated always as identity primary key,
  sample_id bigint not null references public.lab_samples(id) on delete cascade,
  parameter_id bigint not null references public.lab_parameters(id),
  value_number numeric,
  value_bool boolean,
  value_text text,
  -- Copy of the limits the result was judged against (from lab_spec_limits).
  spec_rule_id bigint references public.lab_spec_rules(id) on delete set null,
  target numeric,
  tl_low numeric,
  cl_low numeric,
  cl_high numeric,
  tl_high numeric,
  verdict text not null default 'no_spec'
    check (verdict in ('in_spec', 'warning', 'out_of_spec', 'no_spec', 'no_value')),
  comment text,
  measured_at timestamptz not null default now(),
  measured_by uuid default auth.uid() references public.users(id),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  unique (sample_id, parameter_id),
  check (num_nonnulls(value_number, value_bool, value_text) <= 1)
);
create index lab_results_parameter_idx on public.lab_results (parameter_id, measured_at);
comment on table public.lab_results is
  'One value per parameter of a lab sample, with a copy of the limits and the verdict.';
comment on column public.lab_results.value_bool is
  'presence: true = detected; pass_fail: true = pass.';

-- 4. Judging -------------------------------------------------------------

-- The one place that decides in spec / warning / out of spec. Bounds are
-- inclusive: a value on TL is still in spec. Used by the result trigger, the
-- screens and the import.
create or replace function public.lab_judge(
  p_value_type text, p_value_number numeric, p_value_bool boolean,
  p_tl_low numeric, p_cl_low numeric, p_cl_high numeric, p_tl_high numeric)
returns text language sql immutable set search_path = public, pg_temp as $$
  select case
    when p_value_type = 'number' then case
      when p_value_number is null then 'no_value'
      when coalesce(p_tl_low, p_cl_low, p_cl_high, p_tl_high) is null then 'no_spec'
      when p_value_number < p_tl_low or p_value_number > p_tl_high then 'out_of_spec'
      when p_value_number < p_cl_low or p_value_number > p_cl_high then 'warning'
      else 'in_spec' end
    when p_value_type = 'presence' then case
      when p_value_bool is null then 'no_value'
      when p_tl_high is null then 'no_spec'
      when p_value_bool and p_tl_high = 0 then 'out_of_spec'
      else 'in_spec' end
    when p_value_type = 'pass_fail' then case
      when p_value_bool is null then 'no_value'
      when p_value_bool then 'in_spec'
      else 'out_of_spec' end
    else 'no_spec'  -- text values are not judged
  end;
$$;
revoke execute on function public.lab_judge(text, numeric, boolean, numeric, numeric, numeric, numeric) from public, anon;
grant execute on function public.lab_judge(text, numeric, boolean, numeric, numeric, numeric, numeric) to authenticated, claude_reader;

-- Before insert: copy the limits from the spec rules unless they are given
-- (the import brings its own). Before insert or update: compute the verdict
-- from the stored limits and stamp the row.
create or replace function public.lab_results_prepare()
returns trigger language plpgsql set search_path = public, pg_temp as $$
declare
  v_sample public.lab_samples;
  v_recipe_id bigint;
  v_type text;
  l record;
begin
  select value_type into v_type from public.lab_parameters where id = new.parameter_id;
  select * into v_sample from public.lab_samples where id = new.sample_id;
  if tg_op = 'INSERT' and not exists (
    select 1 from public.lab_sample_type_parameters
    where sample_type = v_sample.sample_type and parameter_id = new.parameter_id) then
    raise exception 'This analysis is not set up for sample type %', v_sample.sample_type;
  end if;
  -- Only beer (a sample with a stage) is judged against the spec bible.
  -- Imports bring the limits they were judged against (or none).
  if tg_op = 'INSERT'
     and v_sample.stage is not null
     and v_sample.source <> 'import'
     and new.spec_rule_id is null
     and coalesce(new.target, new.tl_low, new.cl_low, new.cl_high, new.tl_high) is null then
    select recipe_id into v_recipe_id from public.batches where id = v_sample.batch_id;
    select * into l
    from public.lab_spec_limits(new.parameter_id, v_sample.stage, v_recipe_id, v_sample.package_type);
    if found then
      new.spec_rule_id := l.rule_id;
      new.target := l.target;
      new.tl_low := l.tl_low;
      new.cl_low := l.cl_low;
      new.cl_high := l.cl_high;
      new.tl_high := l.tl_high;
    end if;
  end if;
  new.verdict := public.lab_judge(v_type, new.value_number, new.value_bool,
                                  new.tl_low, new.cl_low, new.cl_high, new.tl_high);
  new.updated_at := now();
  new.updated_by := auth.uid();
  return new;
end;
$$;
revoke execute on function public.lab_results_prepare() from public, anon;
grant execute on function public.lab_results_prepare() to authenticated;

create trigger trg_lab_results_prepare before insert or update on public.lab_results
  for each row execute function public.lab_results_prepare();
create trigger trg_lab_samples_stamp before update on public.lab_samples
  for each row execute function public.lab_stamp();
create trigger trg_lab_requests_stamp before update on public.lab_requests
  for each row execute function public.lab_stamp();

-- 5. Lab requests: taken by the operator, cancelled by Lab ---------------

-- Anyone who may edit batches (the operators) marks an open request taken.
-- "Sample taken" on Active batches: closes the request and registers the
-- sample with the analyses asked for, so it shows in Lab's Result entry.
-- SECURITY DEFINER: the operator (batches edit) cannot write lab tables.
-- Returns the new sample's id.
create or replace function public.lab_request_taken(p_request_id bigint, p_sampled_at timestamptz default null, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public, pg_temp as $$
declare
  r public.lab_requests;
  v_sample_id bigint;
begin
  if not ((select public.can_edit('batches')) or (select public.can_edit('lab'))) then
    raise exception 'Not allowed to mark a lab request as taken' using errcode = '42501';
  end if;
  update public.lab_requests
     set status = 'taken', taken_at = now(), taken_by = auth.uid()
   where id = p_request_id and status = 'open'
  returning * into r;
  if not found then
    raise exception 'Lab request % is not open', p_request_id;
  end if;
  insert into public.lab_samples (sample_type, batch_id, stage, tank_id, batch_hbt_id, package_type, location_note,
                                  sampled_at, lab_request_id, source, comment)
  values ('beer', r.batch_id, r.stage, r.tank_id, r.batch_hbt_id, r.package_type, r.sample_point,
          least(coalesce(p_sampled_at, now()), now()), r.id, 'request', nullif(btrim(coalesce(p_comment, '')), ''))
  returning id into v_sample_id;
  insert into public.lab_results (sample_id, parameter_id)
  select v_sample_id, rp.parameter_id from public.lab_request_parameters rp where rp.request_id = r.id;
  return v_sample_id;
end;
$$;
revoke execute on function public.lab_request_taken(bigint, timestamptz, text) from public, anon;
grant execute on function public.lab_request_taken(bigint, timestamptz, text) to authenticated;

-- 6. Audit: everything lands in batch_audit_log under the sample's batch ---

create trigger trg_lab_samples_audit after insert or update or delete on public.lab_samples
  for each row execute function public.log_batch_change();
create trigger trg_lab_requests_audit after insert or update or delete on public.lab_requests
  for each row execute function public.log_batch_change();

-- lab_results has no batch_id of its own (it is the sample's): look it up.
create or replace function public.lab_results_audit()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_old jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) end;
  v_new jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) end;
begin
  if tg_op = 'UPDATE' and v_old = v_new then
    return null;
  end if;
  insert into public.batch_audit_log (batch_id, table_name, row_id, action, old_data, new_data)
  select s.batch_id, tg_table_name, coalesce(new.id, old.id)::text, lower(tg_op), v_old, v_new
  from (select 1) x
  left join public.lab_samples s on s.id = coalesce(new.sample_id, old.sample_id);
  return null;
end;
$$;
revoke execute on function public.lab_results_audit() from public, anon;

create trigger trg_lab_results_audit after insert or update or delete on public.lab_results
  for each row execute function public.lab_results_audit();

-- Import (Lab › Excel import): samples with their results in one go, so a
-- failed call leaves nothing half done. Rows already in (same import_ref)
-- are skipped. Runs with the caller's rights: RLS applies as usual.
-- p_samples: [{ sample: {...lab_samples}, results: [{...lab_results}] }]
create or replace function public.lab_import_samples(p_samples jsonb)
returns integer language plpgsql set search_path = public, pg_temp as $$
declare
  s jsonb;
  v_id bigint;
  n integer := 0;
begin
  for s in select value from jsonb_array_elements(p_samples) loop
    v_id := null;
    insert into public.lab_samples (sample_type, batch_id, stage, tank_id, package_type, location_note, sampled_at, source, import_ref)
    select x.sample_type, x.batch_id, x.stage, x.tank_id, x.package_type, x.location_note, x.sampled_at, 'import', x.import_ref
    from jsonb_populate_record(null::public.lab_samples, s->'sample') x
    on conflict (import_ref) do nothing
    returning id into v_id;
    if v_id is null then continue; end if;
    insert into public.lab_results (sample_id, parameter_id, value_number, value_bool, target, tl_low, cl_low, cl_high, tl_high, comment, measured_at)
    select v_id, r.parameter_id, r.value_number, r.value_bool, r.target, r.tl_low, r.cl_low, r.cl_high, r.tl_high, r.comment, r.measured_at
    from jsonb_populate_recordset(null::public.lab_results, s->'results') r;
    n := n + 1;
  end loop;
  return n;
end $$;
revoke execute on function public.lab_import_samples(jsonb) from public, anon;
grant execute on function public.lab_import_samples(jsonb) to authenticated;

-- 7. RLS -----------------------------------------------------------------

alter table public.lab_sample_types enable row level security;
alter table public.lab_sample_type_parameters enable row level security;
alter table public.lab_requests enable row level security;
alter table public.lab_request_parameters enable row level security;
alter table public.lab_samples enable row level security;
alter table public.lab_results enable row level security;

-- Sample types: a reference list, read by everyone logged in, kept with the
-- spec bible (settings_qa).
create policy lab_sample_types_select on public.lab_sample_types for select to authenticated using (true);
create policy lab_sample_types_insert on public.lab_sample_types for insert to authenticated
  with check ((select public.can_edit('settings_qa')));
create policy lab_sample_types_update on public.lab_sample_types for update to authenticated
  using ((select public.can_edit('settings_qa'))) with check ((select public.can_edit('settings_qa')));
create policy lab_sample_types_delete on public.lab_sample_types for delete to authenticated
  using ((select public.can_edit('settings_qa')));
create policy lab_sample_type_parameters_select on public.lab_sample_type_parameters for select to authenticated using (true);
create policy lab_sample_type_parameters_insert on public.lab_sample_type_parameters for insert to authenticated
  with check ((select public.can_edit('settings_qa')));
create policy lab_sample_type_parameters_delete on public.lab_sample_type_parameters for delete to authenticated
  using ((select public.can_edit('settings_qa')));

-- Read: Lab, and everyone who sees batches (Active batches, batch report).
create policy lab_requests_select on public.lab_requests for select to authenticated
  using ((select public.can_view('lab')) or (select public.can_view('batches')));
create policy lab_request_parameters_select on public.lab_request_parameters for select to authenticated
  using ((select public.can_view('lab')) or (select public.can_view('batches')));
create policy lab_samples_select on public.lab_samples for select to authenticated
  using ((select public.can_view('lab')) or (select public.can_view('batches')));
create policy lab_results_select on public.lab_results for select to authenticated
  using ((select public.can_view('lab')) or (select public.can_view('batches')));

-- Write: Lab only (the operator goes through lab_request_taken). DELETE follows EDIT.
create policy lab_requests_insert on public.lab_requests for insert to authenticated
  with check ((select public.can_edit('lab')));
create policy lab_requests_update on public.lab_requests for update to authenticated
  using ((select public.can_edit('lab'))) with check ((select public.can_edit('lab')));
create policy lab_requests_delete on public.lab_requests for delete to authenticated
  using ((select public.can_edit('lab')));

create policy lab_request_parameters_insert on public.lab_request_parameters for insert to authenticated
  with check ((select public.can_edit('lab')));
create policy lab_request_parameters_delete on public.lab_request_parameters for delete to authenticated
  using ((select public.can_edit('lab')));

create policy lab_samples_insert on public.lab_samples for insert to authenticated
  with check ((select public.can_edit('lab')));
create policy lab_samples_update on public.lab_samples for update to authenticated
  using ((select public.can_edit('lab'))) with check ((select public.can_edit('lab')));
create policy lab_samples_delete on public.lab_samples for delete to authenticated
  using ((select public.can_edit('lab')));

create policy lab_results_insert on public.lab_results for insert to authenticated
  with check ((select public.can_edit('lab')));
create policy lab_results_update on public.lab_results for update to authenticated
  using ((select public.can_edit('lab'))) with check ((select public.can_edit('lab')));
create policy lab_results_delete on public.lab_results for delete to authenticated
  using ((select public.can_edit('lab')));

revoke all on public.lab_sample_types, public.lab_sample_type_parameters, public.lab_requests, public.lab_request_parameters, public.lab_samples, public.lab_results from anon;
revoke truncate on public.lab_sample_types, public.lab_sample_type_parameters, public.lab_requests, public.lab_request_parameters, public.lab_samples, public.lab_results from authenticated;

commit;
