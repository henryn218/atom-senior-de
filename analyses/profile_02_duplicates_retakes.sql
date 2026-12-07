-- Question: are there many duplicate rows, repeated questions or retaken assessments?
--   - exact duplicate rows (every column identical)
--   - the same question answered more than once in one sitting
--   - the same pupil answering the same question in different sittings (retakes)
--   - the same pupil sitting the same assessment_id more than once
-- Aggregate-only: counts and quantiles of counts, never IDs.

with

responses as (
    select * from {{ source('de_raw', 'responses') }}
),

sittings as (
    select * from {{ source('de_raw', 'assessment_sittings') }}
),

pupils as (
    select * from {{ source('de_raw', 'pupils') }}
),

course_hierarchy as (
    select * from {{ source('de_raw', 'course_hierarchy') }}
),

response_id_counts as (
    select response_id, count(*) as n
    from responses
    group by response_id
),

question_in_session as (
    select session_id, question_id, count(*) as n
    from responses
    group by session_id, question_id
),

pupil_question as (
    select pupil_id, question_id, count(distinct session_id) as n_sessions
    from responses
    group by pupil_id, question_id
),

pupil_assessment as (
    select pupil_id, assessment_id, count(*) as n_sittings
    from sittings
    group by pupil_id, assessment_id
),

final as (
    select
        'exact duplicate rows' as check_name,
        'responses' as table_name,
        count(*) - count(distinct to_json_string(r)) as metric_value,
        cast(null as string) as detail
    from responses as r
    union all
    select 'exact duplicate rows', 'assessment_sittings', count(*) - count(distinct to_json_string(s)), null
    from sittings as s
    union all
    select 'exact duplicate rows', 'pupils', count(*) - count(distinct to_json_string(p)), null
    from pupils as p
    union all
    select 'exact duplicate rows', 'course_hierarchy', count(*) - count(distinct to_json_string(c)), null
    from course_hierarchy as c

    union all
    select 'response_ids appearing >1 time', 'responses', countif(n > 1), null from response_id_counts
    union all
    select 'extra rows from repeated response_ids', 'responses', sum(n - 1), null from response_id_counts

    union all
    select 'session+question pairs answered >1 time', 'responses', countif(n > 1), null from question_in_session
    union all
    select 'extra rows from repeated session+question', 'responses', sum(n - 1), null from question_in_session
    union all
    select 'max answers to one question in one session', 'responses', max(n), null from question_in_session

    union all
    select 'pupil+question pairs seen in >1 session', 'responses', countif(n_sessions > 1), null
    from pupil_question
    union all
    select 'pupil+question pairs total', 'responses', count(*), null from pupil_question
    union all
    select
        'sessions per pupil+question quantiles (0,50,90,99,100)', 'responses', null,
        to_json_string(approx_quantiles(n_sessions, 100)[offset(0)])
        || ',' || to_json_string(approx_quantiles(n_sessions, 100)[offset(50)])
        || ',' || to_json_string(approx_quantiles(n_sessions, 100)[offset(90)])
        || ',' || to_json_string(approx_quantiles(n_sessions, 100)[offset(99)])
        || ',' || to_json_string(approx_quantiles(n_sessions, 100)[offset(100)])
    from pupil_question

    union all
    select 'pupil+assessment pairs sat >1 time', 'assessment_sittings', countif(n_sittings > 1), null
    from pupil_assessment
    union all
    select 'pupil+assessment pairs total', 'assessment_sittings', count(*), null from pupil_assessment
    union all
    select 'max sittings of one assessment by one pupil', 'assessment_sittings', max(n_sittings), null
    from pupil_assessment
)

select * from final
