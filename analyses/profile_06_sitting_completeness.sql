-- Question: do sittings contain the responses they say they do?
--   - total_questions vs the actual number of response rows (and distinct questions) per sitting
--   - max(question_number) vs total_questions
--   - all of the above split by is_complete / is_deleted
-- Aggregate-only: per-sitting counts are computed in a CTE, then only bucket counts are returned.

with

responses as (
    select * from {{ source('de_raw', 'responses') }}
),

sittings as (
    select * from {{ source('de_raw', 'assessment_sittings') }}
),

responses_per_session as (
    select
        session_id,
        count(*) as n_responses,
        count(distinct question_id) as n_distinct_questions,
        max(question_number) as max_question_number,
        countif(is_no_attempt) as n_no_attempt
    from responses
    group by session_id
),

compared as (
    select
        s.is_complete,
        s.is_deleted,
        case
            when r.session_id is null then '0 responses'
            when r.n_responses = s.total_questions then 'responses = total_questions'
            when r.n_responses < s.total_questions then 'responses < total_questions'
            when r.n_responses > s.total_questions then 'responses > total_questions'
            else 'total_questions null'
        end as response_bucket,
        case
            when r.session_id is null then 'n/a'
            when r.n_distinct_questions = s.total_questions then 'distinct q = total'
            when r.n_distinct_questions < s.total_questions then 'distinct q < total'
            when r.n_distinct_questions > s.total_questions then 'distinct q > total'
            else 'total_questions null'
        end as distinct_question_bucket,
        case
            when r.session_id is null then 'n/a'
            when r.max_question_number = s.total_questions then 'max q_number = total'
            when r.max_question_number < s.total_questions then 'max q_number < total'
            when r.max_question_number > s.total_questions then 'max q_number > total'
            else 'null'
        end as question_number_bucket,
        safe_divide(r.n_responses, s.total_questions) as completion_ratio
    from sittings as s
    left join responses_per_session as r on s.session_id = r.session_id
),

final as (
    select
        'responses vs total_questions' as check_name,
        'assessment_sittings' as table_name,
        count(*) as metric_value,
        format('%s | is_complete=%t, is_deleted=%t', response_bucket, is_complete, is_deleted) as detail
    from compared
    group by response_bucket, is_complete, is_deleted
    union all
    select 'distinct questions vs total_questions', 'assessment_sittings', count(*),
        format('%s | is_complete=%t', distinct_question_bucket, is_complete)
    from compared
    group by distinct_question_bucket, is_complete
    union all
    select 'max question_number vs total_questions', 'assessment_sittings', count(*),
        format('%s | is_complete=%t', question_number_bucket, is_complete)
    from compared
    group by question_number_bucket, is_complete
    union all
    select 'completion ratio quantiles (0,10,50,90,100)', 'assessment_sittings', count(*),
        format(
            'is_complete=%t: %.2f, %.2f, %.2f, %.2f, %.2f', is_complete,
            approx_quantiles(completion_ratio, 100)[offset(0)],
            approx_quantiles(completion_ratio, 100)[offset(10)],
            approx_quantiles(completion_ratio, 100)[offset(50)],
            approx_quantiles(completion_ratio, 100)[offset(90)],
            approx_quantiles(completion_ratio, 100)[offset(100)]
        )
    from compared
    group by is_complete
)

select * from final
order by check_name, detail
