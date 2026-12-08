-- Stock unit per ingredient + minimum stock levels (Jaap, 08-12). Plain ASCII.
-- ingredients.unit is the dosing unit of the recipes (g, g/hl, ml/l, ...);
-- stock is counted in another unit (hops dosed in g, stocked in kg). The new
-- column stock_unit is the unit stock and minimum_stock are counted in. The
-- Stock overview converts lots booked in g/kg or ml/l to it (stock-units.js).
-- Default: mass -> kg, volume -> l, hl stays hl.
-- Minimum stock: from "Raw materials - minimum stock levels.xlsx", checked
-- with Jaap and converted to the stock unit (20000 g -> 20 kg). 0 in the list
-- means "no minimum, ordered when needed" and is stored as null.
-- Also: dosing unit for Luna T90 (g) and Natriumbicarbonaat (g/hl), and the
-- duplicate Mosaic T45 in kg (703) is phased out; its one recipe line
-- (Prins Pale Ale (Het Paleisje), 2500 g) moves to Mosaic T45 in g (354).

begin;

alter table public.ingredients add column if not exists stock_unit text;

alter table public.ingredients drop constraint if exists ingredients_stock_unit_check;
alter table public.ingredients add constraint ingredients_stock_unit_check
  check (stock_unit is null or stock_unit in ('kg', 'g', 'l', 'ml', 'hl', 'pcs'));

comment on column public.ingredients.stock_unit is
  'Unit stock and minimum_stock are counted in (kg, g, l, ml, hl, pcs). Lots in another unit of the same kind are converted.';
comment on column public.ingredients.minimum_stock is
  'Minimum stock in stock_unit; null = no minimum (ordered when needed).';

-- Dosing units that were empty.
update public.ingredients set unit = 'g' where id = 691 and unit is null;     -- Luna T90
update public.ingredients set unit = 'g/hl' where id = 371 and unit is null;  -- Natriumbicarbonaat

-- Default stock unit from the dosing unit.
update public.ingredients
set stock_unit = case
    when lower(split_part(unit, '/', 1)) in ('mg', 'g', 'kg') then 'kg'
    when lower(split_part(unit, '/', 1)) in ('ml', 'l') then 'l'
    when lower(split_part(unit, '/', 1)) = 'hl' then 'hl'
  end
where stock_unit is null and unit is not null;

-- Minimum stock: reset for every ingredient on the list, then set the levels.
update public.ingredients set minimum_stock = null
where id in (3, 11, 12, 13, 16, 18, 20, 22, 24, 25, 26, 29, 37, 60, 61, 64, 71, 72, 75, 76, 80, 82, 83, 84, 85, 87, 88, 89, 91, 93, 94, 95, 96, 100, 102, 108, 110, 112, 115, 116, 117, 122, 127, 128, 129, 130, 131, 132, 133, 136, 139, 140, 141, 149, 151, 155, 156, 158, 161, 162, 163, 164, 165, 167, 168, 169, 171, 172, 174, 175, 176, 179, 180, 183, 184, 185, 188, 193, 198, 201, 203, 204, 210, 212, 214, 217, 219, 220, 221, 225, 227, 228, 233, 234, 235, 236, 237, 239, 240, 249, 251, 253, 256, 257, 259, 261, 264, 265, 267, 270, 271, 272, 273, 275, 278, 280, 282, 287, 292, 294, 295, 296, 297, 298, 299, 300, 301, 302, 305, 306, 309, 310, 311, 312, 315, 316, 320, 321, 322, 323, 324, 326, 328, 330, 332, 333, 334, 335, 336, 342, 344, 345, 346, 347, 348, 351, 353, 354, 358, 359, 360, 361, 362, 363, 364, 365, 366, 369, 370, 371, 373, 374, 375, 376, 377, 378, 379, 380, 381, 382, 385, 386, 388, 390, 399, 400, 402, 403, 404, 406, 408, 410, 411, 412, 413, 416, 424, 427, 428, 430, 432, 433, 436, 437, 438, 439, 440, 441, 442, 443, 445, 446, 447, 448, 449, 450, 451, 452, 453, 454, 455, 457, 458, 459, 461, 467, 472, 473, 474, 475, 476, 487, 492, 493, 495, 496, 497, 498, 499, 501, 502, 503, 505, 509, 510, 511, 513, 515, 516, 517, 518, 522, 523, 526, 530, 532, 534, 536, 538, 540, 541, 544, 546, 549, 556, 557, 559, 561, 563, 566, 568, 575, 578, 579, 580, 582, 584, 585, 589, 598, 605, 609, 616, 618, 624, 625, 630, 641, 645, 647, 649, 651, 658, 660, 662, 664, 665, 668, 669, 672, 674, 676, 677, 678, 679, 680, 682, 686, 691, 693, 694, 695, 696, 697, 698, 699, 700, 701, 702, 703, 704, 705, 706, 707, 708, 709, 712);

update public.ingredients i
set minimum_stock = v.minimum
from (values
  (3, 8),  -- Abbaye, kg
  (11, 1),  -- ALDC1, kg
  (12, 50),  -- Alginate 2% solution, l
  (13, 20),  -- Amarillo T90, kg
  (24, 5),  -- Baking Soda, kg
  (26, 5),  -- Banana Split, kg
  (71, 0.5),  -- Brewers Clarex, kg
  (83, 25),  -- Calcium Chloride, kg
  (84, 25),  -- Calcium Sulfaat, kg
  (110, 100),  -- Cascade T90, kg
  (112, 20),  -- Cascade T45, kg
  (117, 20),  -- Centennial T90, kg
  (127, 20),  -- Chinook T90, kg
  (132, 100),  -- Citra T90, kg
  (133, 150),  -- Citra T45, kg
  (141, 20),  -- Columbus T90, kg
  (156, 500),  -- Dextrin, kg
  (165, 0.3),  -- DSM Amygase Mega L, kg
  (171, 100),  -- El Dorado T90, kg
  (172, 20),  -- El Dorado T45, kg
  (185, 2),  -- Filtrase NL Fast, kg
  (188, 5),  -- Flex hop, kg
  (193, 20),  -- Phosphoric Acid, l
  (204, 100),  -- Galaxy T90, kg
  (210, 30),  -- GdV Flavouring Elderflower, l
  (212, 5),  -- GDV Natural Ginger Flavouring, l
  (221, 200),  -- Barley Flakes, kg
  (234, 2.5),  -- Guava aroma, l
  (235, 2),  -- Guava puree, kg
  (236, 20),  -- Hallertau Mittelfrueh T90, kg
  (240, 1000),  -- Oat Flakes, kg
  (256, 3),  -- HopAid, kg
  (257, 3),  -- HopHaze, kg
  (264, 5),  -- Jacmelschil bitter, kg
  (265, 1),  -- Jeneverbes, kg
  (280, 3),  -- Kerry Beer enhancer, kg
  (282, 0.044),  -- Kinine, kg
  (292, 3),  -- Koriander, kg
  (294, 500),  -- Kristalsuiker, kg
  (295, 1),  -- Kruidnagel, kg
  (296, 20),  -- Krush T90, kg
  (299, 3),  -- LA-01, kg
  (300, 25),  -- Lactose, kg
  (311, 2),  -- Lime Aroma, l
  (315, 2),  -- Limoenpuree, kg
  (321, 1.2),  -- Lychee Flavour (Synaco s0802/3), l
  (322, 1),  -- Lychee puree, kg
  (323, 25),  -- Magnesium Sulfaat, kg
  (324, 100),  -- Magnum T90, kg
  (330, 10),  -- Mandarina Bavaria T90, kg
  (332, 3),  -- Mango aroma (Doehler 582541), l
  (333, 7),  -- Mango aroma artN 9.58637, kg
  (334, 3),  -- Mango Aroma (ml/liter), l
  (336, 1),  -- Mango puree, kg
  (348, 100),  -- Lactic Acid, l
  (353, 100),  -- Mosaic T90, kg
  (358, 50),  -- Motueka T90, kg
  (362, 5),  -- Multisense (Doehler), l
  (363, 1000),  -- Munich, kg
  (369, 2),  -- Nagardo, kg
  (370, 10),  -- Natrium Chloride, kg
  (374, 100),  -- Nelson Sauvin T90, kg
  (380, 3),  -- Nottingham, kg
  (385, 100),  -- Ongemoute tarwe, kg
  (386, 5),  -- Orange Flavour (Brenntag), l
  (390, 5),  -- Sweet Orange Peel, kg
  (399, 5000),  -- Pale Ale Malt, kg
  (402, 2),  -- Paprika extract (Pomona) (g/hl), kg
  (406, 1),  -- Passionfruit Puree, kg
  (412, 0.1),  -- Pectinase, kg
  (416, 5000),  -- Pils Malt, kg
  (432, 3),  -- Protafloc, kg
  (449, 2),  -- S-04, kg
  (450, 5),  -- S-33, kg
  (454, 20),  -- Saphir T90, kg
  (459, 20),  -- Simcoe T90, kg
  (461, 16),  -- Simcoe Dynaboost, kg
  (476, 16),  -- Spectrum Cascade, kg
  (498, 100),  -- Super F, l
  (503, 1),  -- Tan Activ, kg
  (511, 1000),  -- Wheat Malt, kg
  (516, 5),  -- Tetrahop 9%, l
  (522, 3),  -- Ultraflow Prime, kg
  (523, 10),  -- US-05, kg
  (534, 10),  -- W-34/70, kg
  (541, 2),  -- Saturated, kg
  (561, 1),  -- Zinksulfaat, kg
  (616, 5),  -- LA-02, kg
  (660, 2)   -- Isy Enhance, kg
) as v(id, minimum)
where i.id = v.id;

-- Mosaic T45: keep the gram version (354), phase out the kg version (703).
update public.recipe_ingredients set ingredient_id = 354 where ingredient_id = 703;
update public.ingredients set status = 'phasing_out' where id = 703;

commit;
