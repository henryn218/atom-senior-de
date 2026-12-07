-- Question: are there nulls, blanks or out-of-range values where there shouldn't be?
--   - null count per column (every column of every source; all are NULLABLE at source)
--   - blank ('' or whitespace) strings in key columns
--   - min/max of timestamps and numerics; finished_at before started_at
--   - seconds_taken distribution (negatives, extremes); is_correct + is_no_attempt conflicts
-- Aggregate-only: countif/min/max/approx_quantiles, never IDs.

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

null_counts as (
    select 'responses' as table_name, column_name, n_null
    from (
        select
            countif(response_id is null) as response_id,
            countif(pupil_id is null) as pupil_id,
            countif(session_id is null) as session_id,
            countif(session_type is null) as session_type,
            countif(question_id is null) as question_id,
            countif(is_correct is null) as is_correct,
            countif(is_no_attempt is null) as is_no_attempt,
            countif(seconds_taken is null) as seconds_taken,
            countif(question_number is null) as question_number,
            countif(answered_at is null) as answered_at
        from responses
    ) unpivot (n_null for column_name in (
        response_id, pupil_id, session_id, session_type, question_id,
        is_correct, is_no_attempt, seconds_taken, question_number, answered_at
    ))
    union all
    select 'assessment_sittings', column_name, n_null
    from (
        select
            countif(session_id is null) as session_id,
            countif(pupil_id is null) as pupil_id,
            countif(assessment_id is null) as assessment_id,
            countif(session_type is null) as session_type,
            countif(style is null) as style,
            countif(year_group_at_sitting is null) as year_group_at_sitting,
            countif(total_questions is null) as total_questions,
            countif(is_complete is null) as is_complete,
            countif(is_deleted is null) as is_deleted,
            countif(started_at is null) as started_at,
            countif(finished_at is null) as finished_at
        from sittings
    ) unpivot (n_null for column_name in (
        session_id, pupil_id, assessment_id, session_type, style, year_group_at_sitting,
        total_questions, is_complete, is_deleted, started_at, finished_at
    ))
    union all
    select 'pupils', column_name, n_null
    from (
        select
            countif(pupil_id is null) as pupil_id,
            countif(is_deleted is null) as is_deleted
        from pupils
    ) unpivot (n_null for column_name in (pupil_id, is_deleted))
    union all
    select 'course_hierarchy', column_name, n_null
    from (
        select
            countif(question_id is null) as question_id,
            countif(atom_id is null) as atom_id,
            countif(subtopic_id is null) as subtopic_id,
            countif(topic_id is null) as topic_id,
            countif(subject_id is null) as subject_id,
            countif(subject_name is null) as subject_name
        from course_hierarchy
    ) unpivot (n_null for column_name in (question_id, atom_id, subtopic_id, topic_id, subject_id, subject_name))
),

final as (
    select
        concat('nulls: ', column_name) as check_name,
        table_name,
        n_null as metric_value,
        cast(null as string) as detail
    from null_counts

    -- blank strings in key columns
    union all
    select 'blank key strings', 'responses',
        countif(trim(response_id) = '' or trim(pupil_id) = '' or trim(session_id) = '' or trim(question_id) = ''),
        null
    from responses
    union all
    select 'blank key strings', 'assessment_sittings',
        countif(trim(session_id) = '' or trim(pupil_id) = '' or trim(assessment_id) = ''), null
    from sittings
    union all
    select 'blank key strings', 'pupils', countif(trim(pupil_id) = ''), null from pupils
    union all
    select 'blank key strings', 'course_hierarchy',
        countif(trim(question_id) = '' or trim(subject_id) = '' or trim(subject_name) = ''), null
    from course_hierarchy

    -- responses: ranges and logical conflicts
    union all
    select 'answered_at range', 'responses', null, format('%t .. %t', min(answered_at), max(answered_at))
    from responses
    union all
    select 'answered_at in the future', 'responses', countif(answered_at > current_timestamp()), null
    from responses
    union all
    select 'question_number range', 'responses', null, format('%d .. %d', min(question_number), max(question_number))
    from responses
    union all
    select 'question_number < 1', 'responses', countif(question_number < 1), null from responses
    union all
    select
        'seconds_taken quantiles (0,1,50,99,100)', 'responses', null,
        format(
            '%d, %d, %d, %d, %d',
            approx_quantiles(seconds_taken, 100)[offset(0)],
            approx_quantiles(seconds_taken, 100)[offset(1)],
            approx_quantiles(seconds_taken, 100)[offset(50)],
            approx_quantiles(seconds_taken, 100)[offset(99)],
            approx_quantiles(seconds_taken, 100)[offset(100)]
        )
    from responses
    union all
    select 'seconds_taken < 0', 'responses', countif(seconds_taken < 0), null from responses
    union all
    select 'seconds_taken = 0', 'responses', countif(seconds_taken = 0), null from responses
    union all
    select 'seconds_taken > 1 hour', 'responses', countif(seconds_taken > 3600), null from responses
    union all
    select 'is_correct x is_no_attempt', 'responses', count(*),
        format('is_correct=%t, is_no_attempt=%t', is_correct, is_no_attempt)
    from responses
    group by is_correct, is_no_attempt

    -- sittings: ranges and logical conflicts
    union all
    select 'started_at range', 'assessment_sittings', null, format('%t .. %t', min(started_at), max(started_at))
    from sittings
    union all
    select 'finished_at range', 'assessment_sittings', null, format('%t .. %t', min(finished_at), max(finished_at))
    from sittings
    union all
    select 'finished_at < started_at', 'assessment_sittings', countif(finished_at < started_at), null from sittings
    union all
    select
        'sitting duration minutes quantiles (0,50,99,100)', 'assessment_sittings', null,
        format(
            '%d, %d, %d, %d',
            approx_quantiles(timestamp_diff(finished_at, started_at, minute), 100)[offset(0)],
            approx_quantiles(timestamp_diff(finished_at, started_at, minute), 100)[offset(50)],
            approx_quantiles(timestamp_diff(finished_at, started_at, minute), 100)[offset(99)],
            approx_quantiles(timestamp_diff(finished_at, started_at, minute), 100)[offset(100)]
        )
    from sittings
    union all
    select 'sittings by is_complete', 'assessment_sittings', count(*), format('is_complete=%t', is_complete)
    from sittings
    group by is_complete
    union all
    select 'finished_at null, by is_complete', 'assessment_sittings', countif(finished_at is null),
        format('is_complete=%t', is_complete)
    from sittings
    group by is_complete
    union all
    select 'total_questions range', 'assessment_sittings', null,
        format('%d .. %d', min(total_questions), max(total_questions))
    from sittings
    union all
    select 'total_questions <= 0', 'assessment_sittings', countif(total_questions <= 0), null from sittings
    union all
    select 'is_deleted', 'pupils', count(*), format('%t', is_deleted) from pupils
    group by is_deleted
    union all
    select 'is_deleted', 'assessment_sittings', count(*), format('%t', is_deleted) from sittings
    group by is_deleted
)

select * from final
order by table_name, check_name, detail
