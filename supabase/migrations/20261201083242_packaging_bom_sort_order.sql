-- Order of the material lines within an SKU (Jaap, 01-12). Additive.
-- Plain ASCII. Applied via the connector and registered as 20261201083242.
--
-- Packaging > SKUs: the lines of a bill of materials are dragged into
-- order; the Filling report lists the book-out materials of each SKU in
-- that order. Existing lines keep the order they were added in (10, 20, ...
-- per SKU).

alter table public.packaging_article_materials
  add column if not exists sort_order integer not null default 0;
comment on column public.packaging_article_materials.sort_order is 'Order of the material lines within an SKU (Packaging, drag and drop; Filling report book-out list).';

update public.packaging_article_materials p set sort_order = r.n * 10
from (select id, row_number() over (partition by article_id order by id) n
      from public.packaging_article_materials) r
where r.id = p.id;
