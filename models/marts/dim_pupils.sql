{#-
    One row per pupil: every pupil in de_raw.pupils, including those with no activity (DQ #12).

    Type-1 (current state): the activity and year-group columns are as of the latest build and
    are for display and filtering. Point-in-time logic uses year_group_at_sitting on the facts.

    Activity comes from sittings only, which are small and grow slowly, so the full rebuild
    stays cheap as responses grow. Deleted sittings are ignored. A sitting's time is
    coalesce(started_at, finished_at), because started_at is null for some sittings (DQ #7).

    latest_year_group: from the most recent sitting that is not an entrance exam and has a UK
    year group (1–13). Entrance exams are mostly recorded as Year 11, 14 or 15 and are the
    latest sitting of the pupils who sat them (DQ #6, #14), so they would mislabel those pupils.
-#}

with

pupils as (

    select
        pupil_id,
        is_deleted
    from {{ ref('stg_de_raw__pupils') }}

),

sittings as (

    select
        session_id,
        pupil_id,
        session_type,
        year_group_at_sitting,
        coalesce(started_at, finished_at) as sitting_at
    from {{ ref('stg_de_raw__assessment_sittings') }}
    where not coalesce(is_deleted, false)

),

sitting_activity as (

    select
        pupil_id,
        count(*) as n_sittings,
        min(sitting_at) as first_sitting_at,
        max(sitting_at) as last_sitting_at
    from sittings
    group by pupil_id

),

latest_year_group as (

    select
        pupil_id,
        year_group_at_sitting as latest_year_group,
        sitting_at as latest_year_group_at
    from sittings
    where
        session_type != 'entrance_exam'
        and year_group_at_sitting between 1 and 13
    qualify row_number() over (
        partition by pupil_id
        order by sitting_at desc nulls last, session_id desc
    ) = 1

),

final as (

    select
        pupils.pupil_id,
        pupils.is_deleted,
        coalesce(sitting_activity.n_sittings, 0) > 0 as has_sittings,
        coalesce(sitting_activity.n_sittings, 0) as n_sittings,
        sitting_activity.first_sitting_at,
        sitting_activity.last_sitting_at,
        latest_year_group.latest_year_group,
        latest_year_group.latest_year_group_at
    from pupils
    left join sitting_activity
        on pupils.pupil_id = sitting_activity.pupil_id
    left join latest_year_group
        on pupils.pupil_id = latest_year_group.pupil_id

)

select
    pupil_id,
    is_deleted,
    has_sittings,
    n_sittings,
    first_sitting_at,
    last_sitting_at,
    latest_year_group,
    latest_year_group_at
from final
