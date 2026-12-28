-- Lab module, step 7: micro rounds (Jaap / Quality, 28-12-2026).
-- Manual input only, like step 3: a micro sample is a lab sample with micro
-- analyses (Add sample or a lab request). It waits in the micro queue until
-- Lab plates it in a round.
--
-- * lab_micro_rounds: a plating round, at most 4 a day (Quality, 12-12):
--   round 1–4 of a plating day, with the day the plates are read (plated + 5
--   days by default).
-- * lab_micro_plates: what was plated in a round. Position 0 is the flow
--   cabinet control, 1–5 the samples, 6 the negative control (sterile
--   water). The day sheet numbers the plates (round - 1) × 6 + position, so
--   round 2 holds plates 7–12, as on the paper sheet.
-- * The two controls are lab samples of their own sample type (flow_cabinet,
--   negative_control), made by lab_micro_start_round(); their limit is 0.
-- * lab_results.colony_count: the colonies counted on the plate. The trigger
--   turns it into cfu/100 ml from the plated volume, capped at 100 as in the
--   micro workbook. The flow cabinet plate has no volume: its value is the
--   count itself.

begin;

-- 1. Sample types of the two control plates -------------------------------

insert into public.lab_sample_types (code, name, sort_order, is_active) values
  ('flow_cabinet', 'Flow cabinet control', 80, true),
  ('negative_control', 'Negative control (sterile water)', 81, true);
insert into public.lab_sample_type_parameters (sample_type, parameter_id)
select t.code, p.id
from public.lab_parameters p
cross join (values ('flow_cabinet'), ('negative_control')) t(code)
where p.category = 'micro';

-- 2. Rounds and plates ----------------------------------------------------

create table public.lab_micro_rounds (
  id bigint generated always as identity primary key,
  plated_on date not null default current_date,
  round_no smallint not null check (round_no between 1 and 4),
  read_on date not null,
  plated_by uuid default auth.uid() references public.users(id),
  -- Set when Lab saves the counts of every plate of the round.
  counts_entered_at timestamptz,
  counts_entered_by uuid references public.users(id),
  comment text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  updated_by uuid references public.users(id),
  unique (plated_on, round_no),
  check (read_on >= plated_on),
  check ((counts_entered_at is null) = (counts_entered_by is null))
);
comment on table public.lab_micro_rounds is
  'A micro plating round: round 1–4 of a plating day, read on read_on.';

create table public.lab_micro_plates (
  id bigint generated always as identity primary key,
  round_id bigint not null references public.lab_micro_rounds(id) on delete cascade,
  position smallint not null check (position between 0 and 6),
  sample_id bigint not null unique references public.lab_samples(id) on delete cascade,
  -- ml filtered; null for the flow cabinet plate (exposed, not filtered).
  volume_ml numeric check (volume_ml > 0),
  created_at timestamptz not null default now(),
  unique (round_id, position),
  check ((position = 0) = (volume_ml is null))
);
create index lab_micro_plates_round_idx on public.lab_micro_plates (round_id);
comment on table public.lab_micro_plates is
  'A sample plated in a micro round. Position 0 = flow cabinet, 1–5 = samples, 6 = negative control. Plate number on the day sheet: (round_no - 1) * 6 + position.';

create trigger trg_lab_micro_rounds_stamp before update on public.lab_micro_rounds
  for each row execute function public.lab_stamp();

-- 3. Colony counts --------------------------------------------------------

alter table public.lab_results add column colony_count integer check (colony_count >= 0);
comment on column public.lab_results.colony_count is
  'Micro: colonies counted on the plate. value_number is then cfu/100 ml from the plated volume (capped at 100).';

-- Runs before trg_lab_results_prepare (triggers fire in name order), which
-- then judges the cfu value.
create or replace function public.lab_results_colony_count()
returns trigger language plpgsql set search_path = public, pg_temp as $$
declare
  v_volume numeric;
  v_plated boolean;
begin
  if new.colony_count is null then
    if tg_op = 'UPDATE' and old.colony_count is not null then
      new.value_number := null;   -- count cleared: the value goes with it
    end if;
    return new;
  end if;
  select true, p.volume_ml into v_plated, v_volume from public.lab_micro_plates p where p.sample_id = new.sample_id;
  if v_plated is null then
    raise exception 'A colony count needs the sample to be plated in a micro round';
  end if;
  new.value_number := case when v_volume is null then new.colony_count
                           else least(100, round(new.colony_count * 100.0 / v_volume)) end;
  return new;
end;
$$;
revoke execute on function public.lab_results_colony_count() from public, anon;
grant execute on function public.lab_results_colony_count() to authenticated;

create trigger trg_lab_results_count before insert or update on public.lab_results
  for each row execute function public.lab_results_colony_count();

-- 4. Starting and undoing a round -----------------------------------------

-- Plates up to 5 waiting samples in the next round of p_plated_on, with the
-- flow cabinet and negative control plates. p_samples: [{ sample_id,
-- volume_ml, parameter_ids }]: parameter_ids are the micro analyses (agars)
-- to plate; empty micro results that are not in it are dropped, missing ones
-- added. Not SECURITY DEFINER: needs Lab edit rights through RLS.
-- Returns the round id.
create or replace function public.lab_micro_start_round(p_plated_on date, p_samples jsonb, p_read_on date default null)
returns bigint language plpgsql set search_path = public, pg_temp as $$
declare
  v_round_id bigint;
  v_round_no smallint;
  v_pos smallint := 0;
  v_all bigint[] := '{}';
  v_ids bigint[];
  s jsonb;
  v_sample public.lab_samples;
  v_control_id bigint;
begin
  if jsonb_typeof(p_samples) <> 'array' or jsonb_array_length(p_samples) not between 1 and 5 then
    raise exception 'A round holds 1 to 5 samples';
  end if;
  -- the lowest free round of the day (an undone round frees its number)
  select min(n) into v_round_no from generate_series(1, 4) n
   where not exists (select 1 from public.lab_micro_rounds where plated_on = p_plated_on and round_no = n);
  if v_round_no is null then
    raise exception 'At most 4 rounds a day: % already has 4', to_char(p_plated_on, 'DD-MM-YYYY');
  end if;
  insert into public.lab_micro_rounds (plated_on, round_no, read_on)
  values (p_plated_on, v_round_no, coalesce(p_read_on, p_plated_on + 5))
  returning id into v_round_id;

  for s in select * from jsonb_array_elements(p_samples) loop
    v_pos := v_pos + 1;
    select * into v_sample from public.lab_samples where id = (s->>'sample_id')::bigint;
    if not found then
      raise exception 'Sample % not found', s->>'sample_id';
    end if;
    if exists (select 1 from public.lab_micro_plates where sample_id = v_sample.id) then
      raise exception 'Sample % is already plated', v_sample.id;
    end if;
    select coalesce(array_agg(x::bigint), '{}') into v_ids from jsonb_array_elements_text(s->'parameter_ids') x;
    if not exists (select 1 from public.lab_parameters where id = any(v_ids) and category = 'micro') then
      raise exception 'Choose at least one agar for sample %', v_sample.id;
    end if;
    delete from public.lab_results r using public.lab_parameters p
     where r.sample_id = v_sample.id and p.id = r.parameter_id and p.category = 'micro'
       and r.parameter_id <> all(v_ids)
       and r.value_number is null and r.value_bool is null and r.colony_count is null;
    insert into public.lab_results (sample_id, parameter_id)
    select v_sample.id, p.id from public.lab_parameters p where p.id = any(v_ids) and p.category = 'micro'
    on conflict (sample_id, parameter_id) do nothing;
    insert into public.lab_micro_plates (round_id, position, sample_id, volume_ml)
    values (v_round_id, v_pos, v_sample.id, coalesce((s->>'volume_ml')::numeric, 50));
    v_all := v_all || v_ids;
  end loop;

  -- The two control plates, on every agar of the round; limit 0.
  for v_pos in select unnest(array[0, 6]) loop
    insert into public.lab_samples (sample_type, location_note, sampled_at)
    values (case v_pos when 0 then 'flow_cabinet' else 'negative_control' end,
            case v_pos when 0 then 'Flow cabinet' else 'Sterile water' end
              || ' · round ' || v_round_no || ' · ' || to_char(p_plated_on, 'DD-MM-YYYY'),
            now())
    returning id into v_control_id;
    insert into public.lab_micro_plates (round_id, position, sample_id, volume_ml)
    values (v_round_id, v_pos, v_control_id, case v_pos when 0 then null else 100 end);
    insert into public.lab_results (sample_id, parameter_id, tl_high)
    select v_control_id, p.id, 0
    from public.lab_parameters p where p.id = any(v_all) and p.category = 'micro';
  end loop;
  return v_round_id;
end;
$$;
revoke execute on function public.lab_micro_start_round(date, jsonb, date) from public, anon;
grant execute on function public.lab_micro_start_round(date, jsonb, date) to authenticated;

-- Undo a round that has no counts yet: the samples go back to the queue, the
-- control samples go. Not SECURITY DEFINER (Lab edit through RLS).
create or replace function public.lab_micro_delete_round(p_round_id bigint)
returns void language plpgsql set search_path = public, pg_temp as $$
declare
  v_controls bigint[];
begin
  if exists (select 1 from public.lab_micro_plates p join public.lab_results r on r.sample_id = p.sample_id
             where p.round_id = p_round_id and (r.colony_count is not null or r.value_number is not null or r.value_bool is not null)) then
    raise exception 'This round has counts already: it cannot be undone';
  end if;
  select array_agg(sample_id) into v_controls from public.lab_micro_plates where round_id = p_round_id and position in (0, 6);
  delete from public.lab_micro_rounds where id = p_round_id;
  if not found then
    raise exception 'Micro round % not found', p_round_id;
  end if;
  delete from public.lab_samples where id = any(v_controls);
end;
$$;
revoke execute on function public.lab_micro_delete_round(bigint) from public, anon;
grant execute on function public.lab_micro_delete_round(bigint) to authenticated;

-- 5. Audit: plates under the sample's batch (as lab_results) -----------------

create trigger trg_lab_micro_plates_audit after insert or update or delete on public.lab_micro_plates
  for each row execute function public.lab_results_audit();

-- 6. RLS -------------------------------------------------------------------

alter table public.lab_micro_rounds enable row level security;
alter table public.lab_micro_plates enable row level security;

create policy lab_micro_rounds_select on public.lab_micro_rounds for select to authenticated
  using ((select public.can_view('lab')) or (select public.can_view('batches')));
create policy lab_micro_plates_select on public.lab_micro_plates for select to authenticated
  using ((select public.can_view('lab')) or (select public.can_view('batches')));

create policy lab_micro_rounds_insert on public.lab_micro_rounds for insert to authenticated
  with check ((select public.can_edit('lab')));
create policy lab_micro_rounds_update on public.lab_micro_rounds for update to authenticated
  using ((select public.can_edit('lab'))) with check ((select public.can_edit('lab')));
create policy lab_micro_rounds_delete on public.lab_micro_rounds for delete to authenticated
  using ((select public.can_edit('lab')));
create policy lab_micro_plates_insert on public.lab_micro_plates for insert to authenticated
  with check ((select public.can_edit('lab')));
create policy lab_micro_plates_update on public.lab_micro_plates for update to authenticated
  using ((select public.can_edit('lab'))) with check ((select public.can_edit('lab')));
create policy lab_micro_plates_delete on public.lab_micro_plates for delete to authenticated
  using ((select public.can_edit('lab')));

revoke all on public.lab_micro_rounds, public.lab_micro_plates from anon;
revoke truncate on public.lab_micro_rounds, public.lab_micro_plates from authenticated;

commit;
