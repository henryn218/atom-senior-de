-- Question: are there orphan records or cross-table inconsistencies?
--   - responses with no sitting, no pupil, or a question missing from course_hierarchy
--   - sittings with no pupil, or with no responses at all
--   - responses whose denormalised pupil_id / session_type disagree with their sitting
--   - responses answered outside their sitting's started_at..finished_at window
--   - activity attached to soft-deleted pupils or sittings
-- Aggregate-only: countif() over left joins, never IDs.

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

-- dedupe keys first so the joins below cannot fan out
sitting_keys as (
    select
        session_id,
        any_value(pupil_id) as pupil_id,
        any_value(session_type) as session_type,
        logical_or(is_deleted) as is_deleted,
        min(started_at) as started_at,
        max(finished_at) as finished_at
    from sittings
    group by session_id
),

pupil_keys as (
    select pupil_id, logical_or(is_deleted) as is_deleted
    from pupils
    group by pupil_id
),

question_keys as (
    select distinct question_id
    from {{ source('de_raw', 'course_hierarchy') }}
),

response_sessions as (
    select distinct session_id
    from responses
),

responses_joined as (
    select
        r.session_id is not null and s.session_id is null as is_missing_sitting,
        r.pupil_id is not null and p.pupil_id is null as is_missing_pupil,
        r.question_id is not null and q.question_id is null as is_missing_question,
        s.session_id is not null and r.pupil_id != s.pupil_id as is_pupil_mismatch,
        s.session_id is not null and r.session_type != s.session_type as is_session_type_mismatch,
        r.answered_at < s.started_at as is_before_start,
        r.answered_at > s.finished_at as is_after_finish,
        coalesce(p.is_deleted, false) as is_deleted_pupil,
        coalesce(s.is_deleted, false) as is_deleted_sitting
    from responses as r
    left join sitting_keys as s on r.session_id = s.session_id
    left join pupil_keys as p on r.pupil_id = p.pupil_id
    left join question_keys as q on r.question_id = q.question_id
),

sittings_joined as (
    select
        s.pupil_id is not null and p.pupil_id is null as is_missing_pupil,
        rs.session_id is null as has_no_responses,
        coalesce(p.is_deleted, false) as is_deleted_pupil,
        coalesce(s.is_deleted, false) as is_deleted,
        s.is_complete
    from sittings as s
    left join pupil_keys as p on s.pupil_id = p.pupil_id
    left join response_sessions as rs on s.session_id = rs.session_id
),

final as (
    select
        'responses with no matching sitting' as check_name,
        'responses' as table_name,
        countif(is_missing_sitting) as metric_value,
        cast(null as string) as detail
    from responses_joined
    union all
    select 'responses with no matching pupil', 'responses', countif(is_missing_pupil), null from responses_joined
    union all
    select 'responses with question not in course_hierarchy', 'responses', countif(is_missing_question), null
    from responses_joined
    union all
    select 'responses whose pupil_id differs from sitting', 'responses', countif(is_pupil_mismatch), null
    from responses_joined
    union all
    select 'responses whose session_type differs from sitting', 'responses', countif(is_session_type_mismatch), null
    from responses_joined
    union all
    select 'responses answered before sitting started_at', 'responses', countif(is_before_start), null
    from responses_joined
    union all
    select 'responses answered after sitting finished_at', 'responses', countif(is_after_finish), null
    from responses_joined
    union all
    select 'responses from soft-deleted pupils', 'responses', countif(is_deleted_pupil), null from responses_joined
    union all
    select 'responses in soft-deleted sittings', 'responses', countif(is_deleted_sitting), null
    from responses_joined

    union all
    select 'sittings with no matching pupil', 'assessment_sittings', countif(is_missing_pupil), null
    from sittings_joined
    union all
    select 'sittings with no responses', 'assessment_sittings', countif(has_no_responses), null from sittings_joined
    union all
    select
        'sittings with no responses, by flags', 'assessment_sittings', countif(has_no_responses),
        format('is_complete=%t, is_deleted=%t', is_complete, is_deleted)
    from sittings_joined
    group by is_complete, is_deleted
    union all
    select 'sittings by soft-deleted pupils', 'assessment_sittings', countif(is_deleted_pupil), null
    from sittings_joined
)

select * from final
order by table_name, check_name, detail
