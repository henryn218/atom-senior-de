-- Question: do entrance-exam (and mock) sittings carry any evidence for the SATs score?
-- For each sitting type the Step 1 rules make eligible (non-survey summative, mock,
-- entrance exam): how many sittings, pupils and assessments there are, how many sittings
-- have no responses, the year-group range and the date range.
-- Then: how many responses the pupils who sat an entrance exam have at all, split by the
-- type of the sitting the response belongs to (orphans included), and the year-group
-- distribution of entrance-exam sittings.
-- Aggregate-only: IDs stay inside CTEs and count(distinct ...); output rows are grouped by
-- sitting type or year group, both low-cardinality.

with

sittings as (
    select * from {{ source('de_raw', 'assessment_sittings') }}
),

responses as (
    select * from {{ source('de_raw', 'responses') }}
),

eligible_sittings as (
    select
        session_id,
        pupil_id,
        assessment_id,
        session_type,
        year_group_at_sitting,
        started_at,
        finished_at
    from sittings
    where
        (session_type = 'summative_assessment' and style != 'survey')
        or session_type in ('mock_session', 'entrance_exam')
),

responses_per_sitting as (
    select
        session_id,
        count(*) as n_responses
    from responses
    group by session_id
),

by_sitting_type as (
    select
        'sitting type summary' as check_name,
        eligible_sittings.session_type as category,
        count(*) as n_sittings,
        count(distinct eligible_sittings.pupil_id) as n_pupils,
        count(distinct eligible_sittings.assessment_id) as n_assessments,
        countif(responses_per_sitting.session_id is null) as n_sittings_no_responses,
        coalesce(sum(responses_per_sitting.n_responses), 0) as n_responses,
        min(eligible_sittings.year_group_at_sitting) as year_group_min,
        max(eligible_sittings.year_group_at_sitting) as year_group_max,
        min(date(eligible_sittings.started_at)) as first_started,
        max(date(eligible_sittings.finished_at)) as last_finished
    from eligible_sittings
    left join responses_per_sitting
        on eligible_sittings.session_id = responses_per_sitting.session_id
    group by eligible_sittings.session_type
),

entrance_exam_pupils as (
    select distinct pupil_id
    from sittings
    where session_type = 'entrance_exam'
),

entrance_exam_pupil_responses as (
    select
        'responses of entrance-exam pupils, by sitting type' as check_name,
        coalesce(sittings.session_type, '(no sitting)') as category,
        cast(null as int64) as n_sittings,
        count(distinct responses.pupil_id) as n_pupils,
        cast(null as int64) as n_assessments,
        cast(null as int64) as n_sittings_no_responses,
        count(*) as n_responses,
        cast(null as int64) as year_group_min,
        cast(null as int64) as year_group_max,
        min(date(responses.answered_at)) as first_started,
        max(date(responses.answered_at)) as last_finished
    from responses
    inner join entrance_exam_pupils
        on responses.pupil_id = entrance_exam_pupils.pupil_id
    left join sittings
        on responses.session_id = sittings.session_id
    group by category
),

entrance_exam_year_groups as (
    select
        'entrance-exam sittings by year group' as check_name,
        cast(year_group_at_sitting as string) as category,
        count(*) as n_sittings,
        count(distinct pupil_id) as n_pupils,
        cast(null as int64) as n_assessments,
        cast(null as int64) as n_sittings_no_responses,
        cast(null as int64) as n_responses,
        min(year_group_at_sitting) as year_group_min,
        max(year_group_at_sitting) as year_group_max,
        min(date(started_at)) as first_started,
        max(date(finished_at)) as last_finished
    from sittings
    where session_type = 'entrance_exam'
    group by category
),

final as (
    select * from by_sitting_type
    union all
    select * from entrance_exam_pupil_responses
    union all
    select * from entrance_exam_year_groups
)

select * from final
order by check_name, category
