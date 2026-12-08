-- The brief: a SATs score for every pupil, in every subject. Checks that the score mart has
-- exactly one row per non-deleted pupil × scoreable subject × window, and the app table
-- exactly one row per non-deleted pupil × scoreable subject: nothing missing, nothing extra.
-- Aggregate-only: returns at most one row of counts, never pupil rows.

{%- set n_windows = var('sats_score_windows') | length %}

with

pupils as (

    select pupil_id
    from {{ ref('dim_pupils') }}
    where not is_deleted

),

subjects as (

    select subject_id
    from {{ ref('dim_subjects') }}
    where is_scoreable

),

expected as (

    select
        pupils.pupil_id,
        subjects.subject_id
    from pupils
    cross join subjects

),

mart_rows as (

    select
        pupil_id,
        subject_id,
        count(*) as n_rows
    from {{ ref('fct_pupil_subject_sats_score') }}
    group by pupil_id, subject_id

),

app_rows as (

    select
        pupil_id,
        subject_id,
        count(*) as n_rows
    from {{ ref('app_pupil_subject_sats_score') }}
    group by pupil_id, subject_id

),

pair_counts as (

    select
        count(*) as n_expected_pairs,
        countif(mart_rows.n_rows is distinct from {{ n_windows }}) as n_pairs_wrong_in_mart,
        countif(app_rows.n_rows is distinct from 1) as n_pairs_wrong_in_app
    from expected
    left join mart_rows
        on
            expected.pupil_id = mart_rows.pupil_id
            and expected.subject_id = mart_rows.subject_id
    left join app_rows
        on
            expected.pupil_id = app_rows.pupil_id
            and expected.subject_id = app_rows.subject_id

),

-- Pairs present in the outputs but not in the spine (e.g. a deleted pupil) show as extras.
checks as (

    select
        pair_counts.n_pairs_wrong_in_mart,
        pair_counts.n_pairs_wrong_in_app,
        (select count(*) from mart_rows) - pair_counts.n_expected_pairs as n_extra_pairs_in_mart,
        (select count(*) from app_rows) - pair_counts.n_expected_pairs as n_extra_pairs_in_app
    from pair_counts

)

select
    n_pairs_wrong_in_mart,
    n_pairs_wrong_in_app,
    n_extra_pairs_in_mart,
    n_extra_pairs_in_app
from checks
where
    n_pairs_wrong_in_mart > 0
    or n_pairs_wrong_in_app > 0
    or n_extra_pairs_in_mart != 0
    or n_extra_pairs_in_app != 0
