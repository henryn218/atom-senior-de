-- Total daily counts must equal the believed responses in int_responses_enriched.
-- Aggregate-only: returns at most one row of totals, never pupil rows.

with

daily as (

    select
        sum(n_answered) as n_answered,
        sum(n_attempted) as n_attempted,
        sum(n_correct) as n_correct
    from {{ ref('int_pupil_subject_daily') }}

),

believed as (

    select
        count(*) as n_answered,
        countif(not is_no_attempt) as n_attempted,
        countif(is_correct) as n_correct
    from {{ ref('int_responses_enriched') }}
    where
        not is_superseded
        and not coalesce(is_sitting_deleted, false)
        and not coalesce(is_pupil_deleted, false)

)

select
    daily.n_answered as daily_n_answered,
    believed.n_answered as believed_n_answered,
    daily.n_attempted as daily_n_attempted,
    believed.n_attempted as believed_n_attempted,
    daily.n_correct as daily_n_correct,
    believed.n_correct as believed_n_correct
from daily
cross join believed
where
    daily.n_answered != believed.n_answered
    or daily.n_attempted != believed.n_attempted
    or daily.n_correct != believed.n_correct
