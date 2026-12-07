-- Question: is each source table at the grain the brief implies?
--   responses: one row per question answered; sittings: one per assessment sat;
--   pupils: one per pupil; course_hierarchy: one per question.
-- Method: compare count(*) with count(distinct <candidate key>). If they are equal,
-- the key is unique. Aggregate-only: returns counts, never IDs.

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

question_fanout as (
    select
        question_id,
        count(*) as n_rows,
        count(distinct subject_id) as n_subjects,
        count(distinct topic_id) as n_topics,
        count(distinct subtopic_id) as n_subtopics,
        count(distinct atom_id) as n_atoms
    from course_hierarchy
    group by question_id
),

final as (
    select
        'row_count' as check_name,
        'responses' as table_name,
        count(*) as metric_value,
        cast(null as string) as detail
    from responses
    union all
    select 'distinct response_id', 'responses', count(distinct response_id), null from responses
    union all
    select 'distinct (session_id, question_id)', 'responses', count(distinct concat(session_id, '|', question_id)), null
    from responses
    union all
    select
        'distinct (session_id, question_number)', 'responses',
        count(distinct concat(session_id, '|', cast(question_number as string))), null
    from responses
    union all
    select
        'distinct (pupil_id, session_id, question_id)', 'responses',
        count(distinct concat(pupil_id, '|', session_id, '|', question_id)), null
    from responses

    union all
    select 'row_count', 'assessment_sittings', count(*), null from sittings
    union all
    select 'distinct session_id', 'assessment_sittings', count(distinct session_id), null from sittings
    union all
    select 'distinct assessment_id', 'assessment_sittings', count(distinct assessment_id), null from sittings
    union all
    select 'distinct pupil_id', 'assessment_sittings', count(distinct pupil_id), null from sittings

    union all
    select 'row_count', 'pupils', count(*), null from pupils
    union all
    select 'distinct pupil_id', 'pupils', count(distinct pupil_id), null from pupils

    union all
    select 'row_count', 'course_hierarchy', count(*), null from course_hierarchy
    union all
    select 'distinct question_id', 'course_hierarchy', count(distinct question_id), null from course_hierarchy
    union all
    select
        'distinct (question_id, atom_id)', 'course_hierarchy',
        count(distinct concat(question_id, '|', atom_id)), null
    from course_hierarchy
    union all
    select 'distinct atom_id', 'course_hierarchy', count(distinct atom_id), null from course_hierarchy
    union all
    select 'questions with >1 row', 'course_hierarchy', countif(n_rows > 1), null from question_fanout
    union all
    select 'questions with >1 subject', 'course_hierarchy', countif(n_subjects > 1), null from question_fanout
    union all
    select 'questions with >1 topic', 'course_hierarchy', countif(n_topics > 1), null from question_fanout
    union all
    select 'questions with >1 subtopic', 'course_hierarchy', countif(n_subtopics > 1), null from question_fanout
    union all
    select 'questions with >1 atom', 'course_hierarchy', countif(n_atoms > 1), null from question_fanout
    union all
    select 'max rows per question', 'course_hierarchy', max(n_rows), null from question_fanout
)

select * from final
