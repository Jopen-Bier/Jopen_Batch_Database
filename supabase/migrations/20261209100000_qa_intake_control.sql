-- QA intake control (Jaap, 09-12). Plain ASCII.
--
-- 1. A CoA can be attached to a book-in: it is an ingredient document of type
--    CoA with lot_id set (one per book-in), so it also shows on the
--    ingredient card with the lot code. Anyone with inventory edit rights may
--    upload (and replace) a CoA of a book-in; the other documents stay with
--    the ingredients rights.
-- 2. QA reviews a book-in: approved (a CoA is required) or rejected (with a
--    reason), with name and timestamp, on lots.qa_status / qa_reviewed_by /
--    qa_reviewed_at / qa_note. Only through qa_review_lot(), which checks the
--    new permission module 'qa_signoff' (admin only until roles are ticked);
--    a guard trigger stops any other change of these columns. Replacing or
--    removing the CoA resets the review.
-- 3. QA reviewers may read the book-ins (lots) and their CoAs.
-- The incoming check of the raw materials person (lots.incoming_inspection)
-- is a different check and stays as it is.

begin;

-- 1. CoA linked to a book-in -----------------------------------------------

alter table public.ingredient_documents
  add column if not exists lot_id bigint references public.lots (id) on delete set null;
create unique index if not exists ingredient_documents_one_coa_per_lot
  on public.ingredient_documents (lot_id) where lot_id is not null;
comment on column public.ingredient_documents.lot_id is
  'Book-in (lot) this CoA belongs to, uploaded on Book in material or QA intake control. One per lot.';

insert into public.permission_modules (module_key, name, sort_order)
values ('qa_signoff', 'QA sign-off', 14)
on conflict (module_key) do nothing;

drop policy if exists ingredient_documents_select on public.ingredient_documents;
create policy ingredient_documents_select on public.ingredient_documents for select to authenticated
  using ((select can_view('ingredients'))
     or (lot_id is not null and ((select can_view('inventory')) or (select can_view('qa_signoff')))));
drop policy if exists ingredient_documents_insert on public.ingredient_documents;
create policy ingredient_documents_insert on public.ingredient_documents for insert to authenticated
  with check ((select can_edit('ingredients')) or (lot_id is not null and (select can_edit('inventory'))));
drop policy if exists ingredient_documents_delete on public.ingredient_documents;
create policy ingredient_documents_delete on public.ingredient_documents for delete to authenticated
  using ((select can_delete('ingredients')) or (lot_id is not null and (select can_edit('inventory'))));

-- Storage: CoA files of a book-in are named <ingredient>/coa-lot-<lot>-<time>_<file>.
drop policy if exists ingredient_documents_select on storage.objects;
create policy ingredient_documents_select on storage.objects for select to authenticated
  using (bucket_id = 'ingredient-documents' and ((select can_view('ingredients'))
     or (name like '%/coa-lot-%' and ((select can_view('inventory')) or (select can_view('qa_signoff'))))));
drop policy if exists ingredient_documents_insert on storage.objects;
create policy ingredient_documents_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'ingredient-documents' and ((select can_edit('ingredients'))
     or (name like '%/coa-lot-%' and (select can_edit('inventory')))));
drop policy if exists ingredient_documents_delete on storage.objects;
create policy ingredient_documents_delete on storage.objects for delete to authenticated
  using (bucket_id = 'ingredient-documents' and ((select can_delete('ingredients'))
     or (name like '%/coa-lot-%' and (select can_edit('inventory')))));

-- 2. QA review of a book-in ------------------------------------------------

alter table public.lots
  add column if not exists qa_status text,
  add column if not exists qa_reviewed_by uuid references public.users (id),
  add column if not exists qa_reviewed_at timestamptz,
  add column if not exists qa_note text;
alter table public.lots drop constraint if exists lots_qa_status_check;
alter table public.lots add constraint lots_qa_status_check
  check (qa_status is null or qa_status in ('approved', 'rejected'));
create index if not exists idx_lots_qa_reviewed_by on public.lots (qa_reviewed_by);
comment on column public.lots.qa_status is 'QA intake control: approved / rejected / null (not reviewed). Set only by qa_review_lot().';
comment on column public.lots.qa_note is 'QA intake control: reason of a rejection.';

-- QA columns change only through qa_review_lot() (or the CoA reset below),
-- which set jopen.qa_review for their own transaction.
create or replace function public.lots_guard_qa()
returns trigger language plpgsql set search_path = public, pg_temp as $$
begin
  if coalesce(current_setting('jopen.qa_review', true), '') = 'on' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    if new.qa_status is not null or new.qa_reviewed_by is not null or new.qa_reviewed_at is not null or new.qa_note is not null then
      raise exception 'QA review fields are set by QA sign-off only';
    end if;
  elsif (new.qa_status, new.qa_reviewed_by, new.qa_reviewed_at, new.qa_note)
        is distinct from (old.qa_status, old.qa_reviewed_by, old.qa_reviewed_at, old.qa_note) then
    raise exception 'QA review fields are set by QA sign-off only';
  end if;
  return new;
end;
$$;
drop trigger if exists trg_lots_guard_qa on public.lots;
create trigger trg_lots_guard_qa before insert or update on public.lots
  for each row execute function public.lots_guard_qa();
revoke execute on function public.lots_guard_qa() from public, anon;

-- p_decision: 'approved' (needs a CoA), 'rejected' (needs a reason) or
-- 'reset' (back to not reviewed). Returns the lot's QA fields.
create or replace function public.qa_review_lot(p_lot_id bigint, p_decision text, p_note text default null)
returns json language plpgsql security definer set search_path = public, pg_temp as $$
declare
  result json;
begin
  if not can_edit('qa_signoff') then
    raise exception 'You do not have the QA sign-off right';
  end if;
  if p_decision not in ('approved', 'rejected', 'reset') then
    raise exception 'Unknown decision %', p_decision;
  end if;
  if not exists (select 1 from lots where id = p_lot_id) then
    raise exception 'Book-in % not found', p_lot_id;
  end if;
  if p_decision = 'approved' and not exists (select 1 from ingredient_documents where lot_id = p_lot_id) then
    raise exception 'Upload the CoA before signing off';
  end if;
  if p_decision = 'rejected' and coalesce(btrim(p_note), '') = '' then
    raise exception 'Give a reason for the rejection';
  end if;
  perform set_config('jopen.qa_review', 'on', true);
  update lots set
    qa_status = case when p_decision = 'reset' then null else p_decision end,
    qa_reviewed_by = case when p_decision = 'reset' then null else auth.uid() end,
    qa_reviewed_at = case when p_decision = 'reset' then null else now() end,
    qa_note = case when p_decision = 'rejected' then btrim(p_note) else null end
  where id = p_lot_id;
  perform set_config('jopen.qa_review', 'off', true);
  select json_build_object('qa_status', qa_status, 'qa_reviewed_by', qa_reviewed_by, 'qa_reviewed_at', qa_reviewed_at, 'qa_note', qa_note)
    into result from lots where id = p_lot_id;
  return result;
end;
$$;
revoke execute on function public.qa_review_lot(bigint, text, text) from public, anon;
grant execute on function public.qa_review_lot(bigint, text, text) to authenticated;

-- A new or removed CoA makes the review start over.
create or replace function public.coa_reset_qa_review()
returns trigger language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_lot bigint := coalesce(new.lot_id, old.lot_id);
begin
  if v_lot is null then
    return coalesce(new, old);
  end if;
  perform set_config('jopen.qa_review', 'on', true);
  update lots set qa_status = null, qa_reviewed_by = null, qa_reviewed_at = null, qa_note = null
  where id = v_lot and qa_status is not null;
  perform set_config('jopen.qa_review', 'off', true);
  return coalesce(new, old);
end;
$$;
drop trigger if exists trg_coa_reset_qa_review on public.ingredient_documents;
create trigger trg_coa_reset_qa_review after insert or delete on public.ingredient_documents
  for each row execute function public.coa_reset_qa_review();
revoke execute on function public.coa_reset_qa_review() from public, anon;

-- 3. QA reviewers read the book-ins -----------------------------------------

drop policy if exists lots_select on public.lots;
create policy lots_select on public.lots for select to authenticated
  using ((select can_view('inventory')) or (select can_view('qa_signoff')));

commit;
