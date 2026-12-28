-- Lab module, step 2: the spec bible rows (V_Spec_bible_Bier.xlsx; sheets
-- Fermenting beer v2, Lager beer v3, Process v2, HBT v3, End product v3).
--
-- Loaded as inactive (is_active = false), waiting for a decision by Quality:
--   * rules for alcohol-free beers (pH 4.1, PU 60 / 80, brewer's yeast 0):
--     JERP has no definition of "alcohol-free" yet;
--   * PU for barrel-aged beers: no recipe field for it.
-- The TPO / HSO / DO rules per oxygen group are active but match no sample
-- until JERP knows each recipe's oxygen group (lab_spec_limits p_beer_group).
-- Not loaded, because they are not lab samples or cannot be expressed as a
-- rule: fermentation pH per phase, fermentation speed, volume ex-brewhouse,
-- yeast viability / pH / temperature / count, PU for contaminated beers,
-- fill volume and keg weight, and the organoleptic descriptions.
-- Fermenting and lager beer are one stage, cellar: in the lab (and in the
-- Excel history) a GLT or LT sample does not say which phase it is in. The
-- micro rules of "Fermenting beer v2" have the same limits as those of
-- "Lager beer v3"; their frequency is kept in the cellar rules.
-- 85 rules.

insert into public.lab_spec_rules
  (parameter_id, stage, band_parameter_id, band_from, band_to, beer_group, package_type,
   limit_mode, target_value, target_offset, tl_low, cl_low, cl_high, tl_high,
   frequency, comment, bible_version, is_active)
select p.id, v.stage, b.id, v.band_from, v.band_to, v.beer_group, v.package_type,
       v.limit_mode, v.target_value, v.target_offset, v.tl_low, v.cl_low, v.cl_high, v.tl_high,
       v.frequency, v.comment, v.bible_version, v.is_active
from (values
  ('original_extract', 'cellar', null, null, null, null, null, 'deviation', null, 0, 0.3, 0.2, 0.2, 0.3, 'Every cooled GLT', null, 'Lager beer v3 (23-07-2026)', true),
  ('final_extract', 'cellar', 'alcohol', 0, 1.19, null, null, 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every cooled GLT', 'alcohol 0.0 - 1.19 %', 'Lager beer v3 (23-07-2026)', true),
  ('final_extract', 'cellar', 'alcohol', 1.2, 5.59, null, null, 'deviation', null, 0, 0.5, 0.3, 0.3, 0.5, 'Every cooled GLT', 'alcohol 1.2 - 5.59 %', 'Lager beer v3 (23-07-2026)', true),
  ('final_extract', 'cellar', 'alcohol', 5.6, null, null, null, 'deviation', null, 0, 1.7, 0.8, 0.8, 1.7, 'Every cooled GLT', 'alcohol ≥ 5.6 %', 'Lager beer v3 (23-07-2026)', true),
  ('alcohol', 'cellar', 'alcohol', 0, 0.09, null, null, 'deviation', null, 0, null, null, null, 0.049, 'Every cooled GLT', '0.0 % beers', 'Lager beer v3 (23-07-2026)', true),
  ('alcohol', 'cellar', 'alcohol', 0.1, 1.19, null, null, 'deviation', null, 0, 0.1, 0.05, 0.05, 0.1, 'Every cooled GLT', 'alcohol 0.1 - 1.19 %', 'Lager beer v3 (23-07-2026)', true),
  ('alcohol', 'cellar', 'alcohol', 1.2, 5.59, null, null, 'deviation', null, 0, 0.4, 0.3, 0.3, 0.47, 'Every cooled GLT', 'alcohol 1.2 - 5.59 %', 'Lager beer v3 (23-07-2026)', true),
  ('alcohol', 'cellar', 'alcohol', 5.6, null, null, null, 'deviation', null, 0, 0.9, 0.8, 0.8, 0.95, 'Every cooled GLT', 'alcohol ≥ 5.6 %', 'Lager beer v3 (23-07-2026)', true),
  ('ph', 'cellar', null, null, null, null, null, 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every cooled GLT', 'All other beers', 'Lager beer v3 (23-07-2026)', true),
  ('ph', 'cellar', null, null, null, null, null, 'deviation', 4.1, 0, 0.2, 0.1, 0.05, 0.1, 'Every cooled GLT', 'Alcohol-free beers: waiting for the definition of alcohol-free', 'Lager beer v3 (23-07-2026)', false),
  ('dissolved_o2', 'cellar', null, null, null, null, null, 'absolute', null, 0, null, null, 10, 15, 'After push-over or before processing', 'Measured by brewers', 'Lager beer v3 (23-07-2026)', true),
  ('wln_bacteria', 'cellar', null, null, null, null, null, 'absolute', null, 0, null, null, null, 25, 'Every 2 or 3 LTs; fermenting beer: two days max before harvesting', '< 25', 'Lager beer v3 (23-07-2026)', true),
  ('nbb_a_bacteria', 'cellar', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every 2 or 3 LTs; fermenting beer: two days max before harvesting', null, 'Lager beer v3 (23-07-2026)', true),
  ('rr_bacteria', 'cellar', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every 2 or 3 LTs; fermenting beer: two days max before harvesting', null, 'Lager beer v3 (23-07-2026)', true),
  ('nbb_a_yeast', 'cellar', null, null, null, null, null, 'absolute', null, 0, null, null, null, 100, 'Every 2 or 3 LTs; fermenting beer: two days max before harvesting', 'Brewer''s yeast < 100', 'Lager beer v3 (23-07-2026)', true),
  ('nbb_b', 'cellar', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'On request', 'Presence', 'Lager beer v3 (23-07-2026)', true),
  ('pasteurization', 'processing', 'turbidity_lab', null, 29.99, null, null, 'absolute', 15, 0, 13, 14, 16, 17, 'During processing', 'Clear beers < 30 EBC haze', 'Process v2 (09-10-2026)', true),
  ('pasteurization', 'processing', 'turbidity_lab', 30, null, null, null, 'absolute', 30, 0, 28, 29, 31, 32, 'During processing', 'Hazy beers > 30 EBC haze', 'Process v2 (09-10-2026)', true),
  ('pasteurization', 'processing', null, null, null, null, null, 'absolute', 80, 0, 78, 79, 81, 82, 'During processing', 'Alcohol-free beers without Nagardo. Alcohol-free beers: waiting for the definition of alcohol-free', 'Process v2 (09-10-2026)', false),
  ('pasteurization', 'processing', null, null, null, null, null, 'absolute', 60, 0, 58, 59, 61, 62, 'During processing', 'Alcohol-free beers with Nagardo. Alcohol-free beers: waiting for the definition of alcohol-free', 'Process v2 (09-10-2026)', false),
  ('pasteurization', 'processing', null, null, null, null, null, 'absolute', 80, 0, 78, 79, 81, 82, 'During processing', 'Barrel aged, diastaticus risk: no recipe field for this yet', 'Process v2 (09-10-2026)', false),
  ('dissolved_o2', 'processing', null, null, null, null, null, 'absolute', null, 0, null, null, 15, 20, 'Every hour or more often', '< 15', 'Process v2 (09-10-2026)', true),
  ('co2', 'processing', null, null, null, null, 'bottle', 'deviation', null, 0.2, 0.2, 0.1, 0.1, 0.2, 'Every hour or more often', 'Target + 0.2 g/L, at 20 °C', 'Process v2 (09-10-2026)', true),
  ('co2', 'processing', null, null, null, null, 'can', 'deviation', null, 0.2, 0.2, 0.1, 0.1, 0.2, 'Every hour or more often', 'Target + 0.2 g/L, at 20 °C', 'Process v2 (09-10-2026)', true),
  ('co2', 'processing', null, null, null, null, 'keg', 'deviation', null, 0.2, 0.2, 0.1, 0.1, 0.2, 'Every hour or more often', 'Target + 0.2 g/L, at 20 °C', 'Process v2 (09-10-2026)', true),
  ('original_extract', 'hbt', null, null, null, null, null, 'deviation', null, 0, 0.3, 0.2, 0.2, 0.3, 'Every HBT', null, 'HBT v3 (09-10-2026)', true),
  ('final_extract', 'hbt', 'alcohol', 0, 1.19, null, null, 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'alcohol 0.0 - 1.19 %', 'HBT v3 (09-10-2026)', true),
  ('final_extract', 'hbt', 'alcohol', 1.2, 5.59, null, null, 'deviation', null, 0, 0.5, 0.3, 0.3, 0.5, 'Every HBT', 'alcohol 1.2 - 5.59 %', 'HBT v3 (09-10-2026)', true),
  ('final_extract', 'hbt', 'alcohol', 5.6, null, null, null, 'deviation', null, 0, 1.7, 0.8, 0.8, 1.7, 'Every HBT', 'alcohol ≥ 5.6 %', 'HBT v3 (09-10-2026)', true),
  ('alcohol', 'hbt', 'alcohol', 0, 0.04, null, null, 'deviation', null, 0, null, null, null, 0.049, 'Every HBT', '0.0 % beers', 'HBT v3 (09-10-2026)', true),
  ('alcohol', 'hbt', 'alcohol', 0.05, 1.19, null, null, 'deviation', null, 0, 0.1, 0.05, 0.05, 0.1, 'Every HBT', 'alcohol 0.05 - 1.19 %', 'HBT v3 (09-10-2026)', true),
  ('alcohol', 'hbt', 'alcohol', 1.2, 5.59, null, null, 'deviation', null, 0, 0.4, 0.3, 0.3, 0.47, 'Every HBT', 'alcohol 1.2 - 5.59 %', 'HBT v3 (09-10-2026)', true),
  ('alcohol', 'hbt', 'alcohol', 5.6, null, null, null, 'deviation', null, 0, 0.9, 0.8, 0.8, 0.95, 'Every HBT', 'alcohol ≥ 5.6 %', 'HBT v3 (09-10-2026)', true),
  ('bitterness', 'hbt', 'bitterness', null, 34.99, null, null, 'deviation', null, 0, 3, 2, 2, 3, 'One HBT per batch', '< 35 EBU. Measured for contract beers only', 'HBT v3 (09-10-2026)', true),
  ('bitterness', 'hbt', 'bitterness', 35, null, null, null, 'deviation', null, 0, 5, 3, 3, 5, 'One HBT per batch', '≥ 35 EBU. Measured for contract beers only', 'HBT v3 (09-10-2026)', true),
  ('color', 'hbt', 'color', null, 59.99, null, null, 'deviation', null, 0, 3, 2, 2, 3, 'Every HBT', '0 - 59.99 EBC', 'HBT v3 (09-10-2026)', true),
  ('color', 'hbt', 'color', 60, 99.99, null, null, 'deviation', null, 0, 7, 4, 4, 7, 'Every HBT', '60 - 99.99 EBC', 'HBT v3 (09-10-2026)', true),
  ('color', 'hbt', 'color', 100, null, null, null, 'deviation', null, 0, 30, 20, 20, 30, 'Every HBT', '≥ 100 EBC', 'HBT v3 (09-10-2026)', true),
  ('ph', 'hbt', null, null, null, null, null, 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'All other beers', 'HBT v3 (09-10-2026)', true),
  ('ph', 'hbt', null, null, null, null, null, 'deviation', 4.1, 0, 0.2, 0.1, 0.05, 0.1, 'Every HBT', 'Alcohol-free beers: waiting for the definition of alcohol-free', 'HBT v3 (09-10-2026)', false),
  ('turbidity_lab', 'hbt', 'turbidity_lab', null, 9.99, null, null, 'deviation', null, 0, 3, 2, 2, 3, 'Every HBT', 'At 20 °C, haze 0 - 9.99', 'HBT v3 (09-10-2026)', true),
  ('turbidity_lab', 'hbt', 'turbidity_lab', 10, 69.99, null, null, 'deviation', null, 0, 10, 5, 5, 10, 'Every HBT', 'At 20 °C, haze 10 - 69.99', 'HBT v3 (09-10-2026)', true),
  ('turbidity_lab', 'hbt', 'turbidity_lab', 70, 119.99, null, null, 'deviation', null, 0, 30, 15, 15, 30, 'Every HBT', 'At 20 °C, haze 70 - 119.99', 'HBT v3 (09-10-2026)', true),
  ('turbidity_lab', 'hbt', 'turbidity_lab', 120, null, null, null, 'deviation', null, 0, 50, 25, 25, 50, 'Every HBT', 'At 20 °C, haze ≥ 120', 'HBT v3 (09-10-2026)', true),
  ('co2', 'hbt', null, null, null, null, 'bottle', 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'At 20 °C', 'HBT v3 (09-10-2026)', true),
  ('co2', 'hbt', null, null, null, null, 'can', 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'At 20 °C', 'HBT v3 (09-10-2026)', true),
  ('co2', 'hbt', null, null, null, null, 'keg', 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'At 20 °C', 'HBT v3 (09-10-2026)', true),
  ('dissolved_o2', 'hbt', null, null, null, null, 'bottle', 'absolute', null, 0, null, null, null, 20, 'Every HBT', '< 20, bottle and can', 'HBT v3 (09-10-2026)', true),
  ('dissolved_o2', 'hbt', null, null, null, null, 'can', 'absolute', null, 0, null, null, null, 20, 'Every HBT', '< 20, bottle and can', 'HBT v3 (09-10-2026)', true),
  ('dissolved_o2', 'hbt', null, null, null, null, 'keg', 'absolute', null, 0, null, null, 20, 40, 'Every HBT', 'Keg', 'HBT v3 (09-10-2026)', true),
  ('wln_bacteria', 'hbt', null, null, null, null, null, 'absolute', null, 0, null, null, null, 25, 'Every HBT', '< 25, all beers', 'HBT v3 (09-10-2026)', true),
  ('nbb_a_bacteria', 'hbt', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every HBT', 'All beers', 'HBT v3 (09-10-2026)', true),
  ('rr_bacteria', 'hbt', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'On request', 'All beers', 'HBT v3 (09-10-2026)', true),
  ('nbb_a_yeast', 'hbt', null, null, null, null, null, 'absolute', null, 0, null, null, null, 5, 'Every HBT', 'Brewer''s yeast < 5, all beers except alcohol-free', 'HBT v3 (09-10-2026)', true),
  ('nbb_a_yeast', 'hbt', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every HBT', 'Brewer''s yeast 0 for alcohol-free beers. Alcohol-free beers: waiting for the definition of alcohol-free', 'HBT v3 (09-10-2026)', false),
  ('wln_yeast', 'hbt', null, null, null, null, null, 'absolute', null, 0, null, null, null, 5, 'Every HBT', 'Brewer''s yeast < 5, all beers except alcohol-free', 'HBT v3 (09-10-2026)', true),
  ('wln_yeast', 'hbt', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every HBT', 'Brewer''s yeast 0 for alcohol-free beers. Alcohol-free beers: waiting for the definition of alcohol-free', 'HBT v3 (09-10-2026)', false),
  ('original_extract', 'end_product', null, null, null, null, null, 'deviation', null, 0, 0.3, 0.2, 0.2, 0.3, 'Every HBT', null, 'End product v3 (09-10-2026)', true),
  ('final_extract', 'end_product', 'alcohol', 0, 1.19, null, null, 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'alcohol 0.0 - 1.19 %', 'End product v3 (09-10-2026)', true),
  ('final_extract', 'end_product', 'alcohol', 1.2, 5.59, null, null, 'deviation', null, 0, 0.5, 0.3, 0.3, 0.5, 'Every HBT', 'alcohol 1.2 - 5.59 %', 'End product v3 (09-10-2026)', true),
  ('final_extract', 'end_product', 'alcohol', 5.6, null, null, null, 'deviation', null, 0, 1.7, 0.8, 0.8, 1.7, 'Every HBT', 'alcohol ≥ 5.6 %', 'End product v3 (09-10-2026)', true),
  ('alcohol', 'end_product', 'alcohol', 0, 0.04, null, null, 'deviation', null, 0, null, null, null, 0.049, 'Every HBT', '0.0 % beers', 'End product v3 (09-10-2026)', true),
  ('alcohol', 'end_product', 'alcohol', 0.05, 1.19, null, null, 'deviation', null, 0, 0.1, 0.05, 0.05, 0.1, 'Every HBT', 'alcohol 0.05 - 1.19 %', 'End product v3 (09-10-2026)', true),
  ('alcohol', 'end_product', 'alcohol', 1.2, 5.59, null, null, 'deviation', null, 0, 0.5, 0.3, 0.3, 0.5, 'Every HBT', 'alcohol 1.2 - 5.59 %', 'End product v3 (09-10-2026)', true),
  ('alcohol', 'end_product', 'alcohol', 5.6, null, null, null, 'deviation', null, 0, 1, 0.8, 0.8, 1, 'Every HBT', 'alcohol ≥ 5.6 %', 'End product v3 (09-10-2026)', true),
  ('ph', 'end_product', null, null, null, null, null, 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'All other beers', 'End product v3 (09-10-2026)', true),
  ('ph', 'end_product', null, null, null, null, null, 'deviation', 4.1, 0, 0.2, 0.1, 0.05, 0.1, 'Every HBT', 'Alcohol-free beers: waiting for the definition of alcohol-free', 'End product v3 (09-10-2026)', false),
  ('foam', 'end_product', null, null, null, null, 'bottle', 'absolute', 250, 0, 60, null, null, null, null, 'All formats except keg. Bible reads "60 | 250": TL- 60 s, target 250 s (to confirm)', 'End product v3 (09-10-2026)', true),
  ('foam', 'end_product', null, null, null, null, 'can', 'absolute', 250, 0, 60, null, null, null, null, 'All formats except keg. Bible reads "60 | 250": TL- 60 s, target 250 s (to confirm)', 'End product v3 (09-10-2026)', true),
  ('co2', 'end_product', null, null, null, null, 'bottle', 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'At 20 °C', 'End product v3 (09-10-2026)', true),
  ('co2', 'end_product', null, null, null, null, 'can', 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'At 20 °C', 'End product v3 (09-10-2026)', true),
  ('co2', 'end_product', null, null, null, null, 'keg', 'deviation', null, 0, 0.2, 0.1, 0.1, 0.2, 'Every HBT', 'At 20 °C', 'End product v3 (09-10-2026)', true),
  ('tpo', 'end_product', null, null, null, 1, null, 'absolute', null, 0, null, null, 50, 150, 'Every batch: bottle 33 cl, can 33 and 44 cl, keg (DO only)', 'Group 1. Waiting for the oxygen group per recipe (1 = dry-hopped, IPA, alcohol-free; 2 = other styles)', 'End product v3 (09-10-2026)', true),
  ('headspace_o2', 'end_product', null, null, null, 1, null, 'absolute', null, 0, null, null, 25, 100, 'Every batch: bottle 33 cl, can 33 and 44 cl, keg (DO only)', 'Group 1. Waiting for the oxygen group per recipe (1 = dry-hopped, IPA, alcohol-free; 2 = other styles)', 'End product v3 (09-10-2026)', true),
  ('dissolved_o2', 'end_product', null, null, null, 1, null, 'absolute', null, 0, null, null, 25, 50, 'Every batch: bottle 33 cl, can 33 and 44 cl, keg (DO only)', 'Group 1. Waiting for the oxygen group per recipe (1 = dry-hopped, IPA, alcohol-free; 2 = other styles)', 'End product v3 (09-10-2026)', true),
  ('tpo', 'end_product', null, null, null, 2, null, 'absolute', null, 0, null, null, 50, 400, 'Every batch: bottle 33 cl, can 33 and 44 cl, keg (DO only)', 'Group 2. Waiting for the oxygen group per recipe (1 = dry-hopped, IPA, alcohol-free; 2 = other styles)', 'End product v3 (09-10-2026)', true),
  ('headspace_o2', 'end_product', null, null, null, 2, null, 'absolute', null, 0, null, null, 25, 300, 'Every batch: bottle 33 cl, can 33 and 44 cl, keg (DO only)', 'Group 2. Waiting for the oxygen group per recipe (1 = dry-hopped, IPA, alcohol-free; 2 = other styles)', 'End product v3 (09-10-2026)', true),
  ('dissolved_o2', 'end_product', null, null, null, 2, null, 'absolute', null, 0, null, null, 25, 100, 'Every batch: bottle 33 cl, can 33 and 44 cl, keg (DO only)', 'Group 2. Waiting for the oxygen group per recipe (1 = dry-hopped, IPA, alcohol-free; 2 = other styles)', 'End product v3 (09-10-2026)', true),
  ('wln_bacteria', 'end_product', null, null, null, null, null, 'absolute', null, 0, null, null, null, 25, 'Every HBT', '< 25, all beers', 'End product v3 (09-10-2026)', true),
  ('nbb_a_bacteria', 'end_product', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every HBT', 'All beers', 'End product v3 (09-10-2026)', true),
  ('rr_bacteria', 'end_product', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'On request', 'All beers', 'End product v3 (09-10-2026)', true),
  ('nbb_a_yeast', 'end_product', null, null, null, null, null, 'absolute', null, 0, null, null, null, 5, 'Every HBT', 'Brewer''s yeast < 5, all beers except alcohol-free', 'End product v3 (09-10-2026)', true),
  ('nbb_a_yeast', 'end_product', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every HBT', 'Brewer''s yeast 0 for alcohol-free beers. Alcohol-free beers: waiting for the definition of alcohol-free', 'End product v3 (09-10-2026)', false),
  ('wln_yeast', 'end_product', null, null, null, null, null, 'absolute', null, 0, null, null, null, 5, 'Every HBT', 'Brewer''s yeast < 5, all beers except alcohol-free', 'End product v3 (09-10-2026)', true),
  ('wln_yeast', 'end_product', null, null, null, null, null, 'absolute', null, 0, null, null, null, 0, 'Every HBT', 'Brewer''s yeast 0 for alcohol-free beers. Alcohol-free beers: waiting for the definition of alcohol-free', 'End product v3 (09-10-2026)', false)
) as v(parameter_code, stage, band_code, band_from, band_to, beer_group, package_type,
       limit_mode, target_value, target_offset, tl_low, cl_low, cl_high, tl_high,
       frequency, comment, bible_version, is_active)
join public.lab_parameters p on p.code = v.parameter_code
left join public.lab_parameters b on b.code = v.band_code;
