-- Suppliers for ingredients without one, from Ingredients_without_supplier_2026-11-25.xlsx
-- (proposals by Daniel). 'NA' rows are left empty (no supplier needed / unknown).
-- Names mapped to the suppliers table: Murphy and Sons -> Murphy and Son,
-- Barth Haas -> BarthHaas, YCH -> Yakima Chief Hops, WHC -> WHC Labs.
-- Seven suppliers are new and are added first (ingredients.supplier is a
-- foreign key to suppliers.name).
-- Only fills supplier where supplier, supplier_2 and supplier_3 are all empty;
-- each changed ingredient gets a minor version and a revision entry.
insert into public.suppliers (name, product, is_active)
select v.name, v.product, true from (values
  ('Acai Amsterdam','Fruit puree'),
  ('Erbslöh','Enzymes'),
  ('Hopsteiner','Hops'),
  ('Mocca d''Or','Coffee'),
  ('Sigma-Aldrich','Chemicals'),
  ('Silva Chimica','Tannins'),
  ('Stanglmair','Hops')
) v(name, product)
where not exists (select 1 from public.suppliers s where s.name = v.name);

create temporary table _supplier_fill (id bigint, supplier text);
insert into _supplier_fill values
(433,'Murphy and Son'),
(503,'Silva Chimica'),
(509,'Brouwland'),
(385,'SBI'),
(158,'Brenntag'),
(660,'SBI'),
(76,'Fermentis'),
(176,'HVB'),
(559,'Jacob Hooy'),
(379,'SBI'),
(578,'SBI'),
(140,'Mocca d''Or'),
(88,'SBI'),
(651,'Brouwland'),
(169,'HVB'),
(95,'SBI'),
(698,'Jacob Hooy'),
(611,'SBI'),
(310,'Jacob Hooy'),
(544,'Neroliane'),
(585,'Davidse'),
(234,'Synaco'),
(280,'Kerry'),
(295,'Jacob Hooy'),
(370,'HVB'),
(624,'SBI'),
(408,'Fruitlife'),
(412,'WHC Labs'),
(605,'Hopsteiner'),
(253,'SBI'),
(332,'Doehler'),
(359,'Yakima Chief Hops'),
(366,'Brouwland'),
(580,'HVB'),
(439,'SBI'),
(282,'Sigma-Aldrich'),
(139,'NutriBoost'),
(273,'Jacob Hooy'),
(430,'Rungis'),
(667,'BarthHaas'),
(131,'Weyermann'),
(136,'Jacob Hooy'),
(214,'Jacob Hooy'),
(658,'Fermentis'),
(682,'Stanglmair'),
(198,'Davidse'),
(609,'Davidse'),
(618,'Rungis'),
(622,'Escarpment'),
(664,'Fruitlife'),
(630,'Fruitlife'),
(18,'Jacob Hooy'),
(598,'Brouwland'),
(122,'Novonensis'),
(321,'Synaco'),
(335,'Synaco'),
(382,'Novonensis'),
(388,'Jacob Hooy'),
(625,'Acai Amsterdam'),
(697,'HVB'),
(467,'Charles Faram'),
(543,'Doehler'),
(699,'HVB'),
(704,'Erbslöh'),
(64,'HVB'),
(80,'Biova'),
(164,'SBI'),
(312,'Rungis'),
(346,'SBI'),
(371,'HVB'),
(453,'Yakima Chief Hops'),
(576,'SBI');

create temporary table _supplier_todo as
select i.id, i.version_major, i.version_minor, f.supplier
from public.ingredients i join _supplier_fill f on f.id = i.id
where i.version_status = 'current' and i.status in ('active', 'phasing_out', 'draft')
  and i.supplier is null and i.supplier_2 is null and i.supplier_3 is null;

update public.ingredients i
set supplier = t.supplier, version_minor = t.version_minor + 1,
    updated_by = (select id from public.users where name = 'Jaap Litjens')
from _supplier_todo t where i.id = t.id;

insert into public.ingredient_revisions (ingredient_id, version_major, version_minor, date, changed_by_name, change_description, user_id)
select t.id, t.version_major, t.version_minor + 1, current_date, 'Jaap Litjens',
  'Supplier set to ' || t.supplier || ' (review 25 Nov 2026)', u.id
from _supplier_todo t cross join (select id from public.users where name = 'Jaap Litjens') u;

drop table _supplier_fill, _supplier_todo;
