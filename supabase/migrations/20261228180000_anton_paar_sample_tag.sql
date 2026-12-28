-- "Sample to lab" becomes "Anton Paar sample" (Jaap, 28-12-2026): it is the
-- Anton Paar sample, and "lab" was confused with other samples.
--   - tag 14: code sample_lab -> anton_paar_sample, label "Anton Paar sample"
--   - Settings › Cellar plan part label
--   - generate_recipe_cellar_steps writes the new step title
--   - existing plan steps titled "Sample to lab" (recipes and batches) get it too
-- Nothing looks up this tag by its code (the generator takes the part's tag),
-- so the code can change. The internal part kind / generated_key
-- 'sample_lab' stays: it only links generated steps to their part.

update public.cellar_action_tags
set code = 'anton_paar_sample', label = 'Anton Paar sample'
where code = 'sample_lab';

update public.cellar_plan_parts
set label = 'Anton Paar sample'
where kind = 'sample_lab' and label = 'Sample to lab';

do $$
declare
  v_fn regprocedure := 'public.generate_recipe_cellar_steps'::regproc::regprocedure;
  v_def text := pg_get_functiondef(v_fn);
  v_new text;
begin
  v_new := replace(v_def, $s$'sample_lab', v_tag, 'Sample to lab',$s$, $s$'sample_lab', v_tag, 'Anton Paar sample',$s$);
  if v_new = v_def then raise exception 'generate_recipe_cellar_steps: "Sample to lab" title not found'; end if;
  execute v_new;
end;
$$;

update public.recipe_cellar_steps set title = 'Anton Paar sample' where title = 'Sample to lab';
update public.batch_cellar_steps set title = 'Anton Paar sample' where title = 'Sample to lab';
