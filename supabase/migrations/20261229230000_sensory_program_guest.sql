-- A program can also propose a beer we did not brew (Jaap, 29-12-2026).
-- Existing programs do not change: the check on the kind of sample only gets
-- a third value. Such a beer has no taste profile, so not with True to Brand.

alter table sensory.programs drop constraint if exists programs_sample_source_check;
alter table sensory.programs add constraint programs_sample_source_check
  check (sample_source in ('filling', 'trial') or (sample_source = 'guest' and test_type <> 'true_to_brand'));
