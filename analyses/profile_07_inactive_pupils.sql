-- Question: are there pupils with no testing activity at all?
--   - pupils with no sittings, no responses, or only deleted / incomplete sittings
--   - activity distribution per pupil (sittings and responses)
--   - all split by pupils.is_deleted
-- Aggregate-only: per-pupil counts stay inside CTEs; only bucket counts and quantiles are returned.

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

sittings_per_pupil as (
    select
        pupil_id,
        count(*) as n_sittings,
        countif(not coalesce(is_deleted, false)) as n_live_sittings,
        countif(not coalesce(is_deleted, false) and coalesce(is_complete, false)) as n_live_complete_sittings
    from sittings
    group by pupil_id
),

responses_per_pupil as (
    select pupil_id, count(*) as n_responses
    from responses
    group by pupil_id
),

pupil_activity as (
    select
        p.is_deleted,
        coalesce(s.n_sittings, 0) as n_sittings,
        coalesce(s.n_live_sittings, 0) as n_live_sittings,
        coalesce(s.n_live_complete_sittings, 0) as n_live_complete_sittings,
        coalesce(r.n_responses, 0) as n_responses
    from pupils as p
    left join sittings_per_pupil as s on p.pupil_id = s.pupil_id
    left join responses_per_pupil as r on p.pupil_id = r.pupil_id
),

final as (
    select
        'pupils' as check_name,
        'pupils' as table_name,
        count(*) as metric_value,
        format('is_deleted=%t', is_deleted) as detail
    from pupil_activity
    group by is_deleted
    union all
    select 'pupils with no sittings and no responses', 'pupils', countif(n_sittings = 0 and n_responses = 0),
        format('is_deleted=%t', is_deleted)
    from pupil_activity
    group by is_deleted
    union all
    select 'pupils with no sittings', 'pupils', countif(n_sittings = 0), format('is_deleted=%t', is_deleted)
    from pupil_activity
    group by is_deleted
    union all
    select 'pupils with no responses', 'pupils', countif(n_responses = 0), format('is_deleted=%t', is_deleted)
    from pupil_activity
    group by is_deleted
    union all
    select 'pupils with sittings but no responses', 'pupils', countif(n_sittings > 0 and n_responses = 0),
        format('is_deleted=%t', is_deleted)
    from pupil_activity
    group by is_deleted
    union all
    select 'pupils with only deleted sittings', 'pupils', countif(n_sittings > 0 and n_live_sittings = 0),
        format('is_deleted=%t', is_deleted)
    from pupil_activity
    group by is_deleted
    union all
    select 'pupils with no live complete sitting', 'pupils', countif(n_live_complete_sittings = 0),
        format('is_deleted=%t', is_deleted)
    from pupil_activity
    group by is_deleted
    union all
    select 'sittings per pupil quantiles (0,10,50,90,100)', 'pupils', null,
        format(
            '%d, %d, %d, %d, %d',
            approx_quantiles(n_sittings, 100)[offset(0)],
            approx_quantiles(n_sittings, 100)[offset(10)],
            approx_quantiles(n_sittings, 100)[offset(50)],
            approx_quantiles(n_sittings, 100)[offset(90)],
            approx_quantiles(n_sittings, 100)[offset(100)]
        )
    from pupil_activity
    union all
    select 'responses per pupil quantiles (0,10,50,90,100)', 'pupils', null,
        format(
            '%d, %d, %d, %d, %d',
            approx_quantiles(n_responses, 100)[offset(0)],
            approx_quantiles(n_responses, 100)[offset(10)],
            approx_quantiles(n_responses, 100)[offset(50)],
            approx_quantiles(n_responses, 100)[offset(90)],
            approx_quantiles(n_responses, 100)[offset(100)]
        )
    from pupil_activity
    -- the reverse direction: activity whose pupil is not in pupils
    union all
    select 'distinct pupil_ids in sittings not in pupils', 'assessment_sittings',
        count(distinct s.pupil_id), null
    from sittings as s
    left join pupils as p on s.pupil_id = p.pupil_id
    where p.pupil_id is null
    union all
    select 'distinct pupil_ids in responses not in pupils', 'responses',
        count(distinct r.pupil_id), null
    from responses as r
    left join pupils as p on r.pupil_id = p.pupil_id
    where p.pupil_id is null
)

select * from final
order by table_name, check_name, detail
