-- Total daily counts must equal the believed responses in int_responses_enriched:
-- n_responses = every believed response; n_answered, n_attempted and n_correct = the latest
-- believed answer per (session_id, question_id).
-- Aggregate-only: returns at most one row of totals, never pupil rows.

with

daily as (

    select
        sum(n_responses) as n_responses,
        sum(n_answered) as n_answered,
        sum(n_attempted) as n_attempted,
        sum(n_correct) as n_correct
    from {{ ref('int_pupil_subject_daily') }}

),

believed_responses as (

    select
        session_id,
        question_id,
        is_correct,
        is_no_attempt,
        row_number() over (
            partition by session_id, question_id
            order by answered_at desc, response_id desc
        ) = 1 as is_latest_answer
    from {{ ref('int_responses_enriched') }}
    where
        not is_superseded
        and not coalesce(is_sitting_deleted, false)
        and not coalesce(is_pupil_deleted, false)

),

believed as (

    select
        count(*) as n_responses,
        countif(is_latest_answer) as n_answered,
        countif(is_latest_answer and not is_no_attempt) as n_attempted,
        countif(is_latest_answer and is_correct) as n_correct,
        count(distinct to_json_string(struct(session_id, question_id))) as n_session_questions
    from believed_responses

)

select
    daily.n_responses as daily_n_responses,
    believed.n_responses as believed_n_responses,
    daily.n_answered as daily_n_answered,
    believed.n_answered as believed_n_answered,
    believed.n_session_questions as believed_n_session_questions,
    daily.n_attempted as daily_n_attempted,
    believed.n_attempted as believed_n_attempted,
    daily.n_correct as daily_n_correct,
    believed.n_correct as believed_n_correct
from daily
cross join believed
where
    daily.n_responses != believed.n_responses
    or daily.n_answered != believed.n_answered
    or daily.n_answered != believed.n_session_questions
    or daily.n_attempted != believed.n_attempted
    or daily.n_correct != believed.n_correct
