-- Question: are there variants of subject labels (e.g. "Maths" vs "Mathematics")
-- and of the other low-cardinality categoricals?
--   - subject_name frequencies, raw and normalised (lower(trim()))
--   - subject_id <-> subject_name cardinality in both directions
--   - session_type (both tables), style, year_group_at_sitting frequencies
-- Aggregate-only: value frequencies on low-cardinality categorical columns.
-- subject_id is a reference-data code for a handful of subjects, not pupil data.

with

responses as (
    select * from {{ source('de_raw', 'responses') }}
),

sittings as (
    select * from {{ source('de_raw', 'assessment_sittings') }}
),

course_hierarchy as (
    select * from {{ source('de_raw', 'course_hierarchy') }}
),

final as (
    select
        'subject_name (raw, quoted)' as check_name,
        'course_hierarchy' as table_name,
        count(*) as metric_value,
        format('%T', subject_name) as detail
    from course_hierarchy
    group by subject_name
    union all
    select 'subject_name (lower+trim)', 'course_hierarchy', count(*), lower(trim(subject_name))
    from course_hierarchy
    group by lower(trim(subject_name))
    union all
    select 'distinct subject_id', 'course_hierarchy', count(distinct subject_id), null from course_hierarchy
    union all
    select 'subject_id -> names', 'course_hierarchy', count(*), format('%T -> %T', subject_id, subject_name)
    from course_hierarchy
    group by subject_id, subject_name
    union all
    select 'distinct topic_id', 'course_hierarchy', count(distinct topic_id), null from course_hierarchy
    union all
    select 'distinct subtopic_id', 'course_hierarchy', count(distinct subtopic_id), null from course_hierarchy

    union all
    select 'session_type', 'responses', count(*), format('%T', session_type) from responses
    group by session_type
    union all
    select 'session_type', 'assessment_sittings', count(*), format('%T', session_type) from sittings
    group by session_type
    union all
    select 'style', 'assessment_sittings', count(*), format('%T', style) from sittings
    group by style
    union all
    select 'year_group_at_sitting', 'assessment_sittings', count(*), format('%T', year_group_at_sitting) from sittings
    group by year_group_at_sitting
    union all
    select 'session_type x style', 'assessment_sittings', count(*), format('%T / %T', session_type, style)
    from sittings
    group by session_type, style
    union all
    select 'distinct assessment_id per session_type', 'assessment_sittings', count(distinct assessment_id),
        format('%T', session_type)
    from sittings
    group by session_type
)

select * from final
order by table_name, check_name, detail
