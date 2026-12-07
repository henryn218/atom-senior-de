-- Every pupil-subject-day must have exactly one default window, so "the headline score" is
-- unambiguous. Fails if `sats_score_windows` marks zero or several windows as default.
-- Aggregate-only: returns at most one row with a count, never pupil rows.

with

per_day as (

    select countif(is_default_window) as n_default_windows
    from {{ ref('fct_pupil_subject_sats_score_daily') }}
    group by pupil_id, subject_id, score_date

)

select count(*) as n_pupil_subject_days_without_one_default
from per_day
where n_default_windows != 1
having count(*) > 0
