-- Question: which trailing window(s) should the SATs score use (30 / 91 / 182 / 365 days)?
-- For each month-end as_of date and each window length, among pupil-subjects active in
-- the previous 365 days, how many have any eligible evidence in the window, how many
-- have >= 20 eligible questions, and the quartiles of eligible questions answered.
-- Also the overall date span, and how often a pupil-subject is assessed
-- (days between consecutive active days).
-- `quantiles`: coverage rows = quartiles of questions answered (pupil-subjects with any);
-- cadence row = deciles of days between active days.
-- Eligibility follows the proposed Step 1 rules in the README.
-- Known quirk: as_of dates step by one month from the first month-end, so they drift
-- (Nov 30, Dec 30, Jan 30, then the 28th from February). Fine for coverage profiling.
-- Aggregate-only: per-pupil counts stay inside CTEs; only counts and quantiles are returned.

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

deduped_responses as (
    select
        session_id,
        question_id,
        answered_at
    from responses
    qualify row_number() over (
        partition by session_id, question_id
        order by answered_at desc, response_id desc
    ) = 1
),

eligible as (
    select
        sittings.pupil_id,
        course_hierarchy.subject_name,
        date(deduped_responses.answered_at) as answered_date
    from deduped_responses
    inner join sittings
        on deduped_responses.session_id = sittings.session_id
    inner join course_hierarchy
        on deduped_responses.question_id = course_hierarchy.question_id
    where
        (
            (sittings.session_type = 'summative_assessment' and sittings.style != 'survey')
            or sittings.session_type in ('mock_session', 'entrance_exam')
        )
        and sittings.year_group_at_sitting between 1 and 6
        and course_hierarchy.subject_name not in ('Wellbeing', 'Screeners')
),

daily as (
    select
        pupil_id,
        subject_name,
        answered_date,
        count(*) as n_answered
    from eligible
    group by pupil_id, subject_name, answered_date
),

as_of_dates as (
    select as_of_date
    from
        unnest(generate_date_array(
            (select last_day(min(answered_date)) from daily),
            (select last_day(max(answered_date)) from daily),
            interval 1 month
        )) as as_of_date
),

windows as (
    select window_days
    from unnest([30, 91, 182, 365]) as window_days
),

-- pupil-subjects with any evidence in the 365 days to as_of: the denominator
active as (
    select
        as_of_dates.as_of_date,
        daily.pupil_id,
        daily.subject_name
    from as_of_dates
    inner join daily
        on as_of_dates.as_of_date >= daily.answered_date
        and daily.answered_date > date_sub(as_of_dates.as_of_date, interval 365 day)
    group by as_of_dates.as_of_date, daily.pupil_id, daily.subject_name
),

window_counts as (
    select
        active.as_of_date,
        windows.window_days,
        active.pupil_id,
        active.subject_name,
        coalesce(sum(daily.n_answered), 0) as n_answered
    from active
    cross join windows
    left join daily
        on active.pupil_id = daily.pupil_id
        and active.subject_name = daily.subject_name
        and active.as_of_date >= daily.answered_date
        and daily.answered_date > date_sub(active.as_of_date, interval windows.window_days day)
    group by active.as_of_date, windows.window_days, active.pupil_id, active.subject_name
),

coverage as (
    select
        'coverage' as check_name,
        as_of_date,
        window_days,
        count(*) as n_active_pupil_subjects,
        countif(n_answered > 0) as n_with_any,
        countif(n_answered >= 20) as n_with_20_plus,
        approx_quantiles(if(n_answered > 0, n_answered, null), 4) as quantiles
    from window_counts
    group by as_of_date, window_days
),

gaps as (
    select
        date_diff(
            answered_date,
            lag(answered_date) over (partition by pupil_id, subject_name order by answered_date),
            day
        ) as days_since_previous
    from daily
),

cadence as (
    select
        'days between active days (pupil-subject)' as check_name,
        cast(null as date) as as_of_date,
        cast(null as int64) as window_days,
        count(*) as n_active_pupil_subjects,
        cast(null as int64) as n_with_any,
        cast(null as int64) as n_with_20_plus,
        approx_quantiles(days_since_previous, 10) as quantiles
    from gaps
    where days_since_previous is not null
),

span as (
    select
        format('date span %t to %t', min(answered_date), max(answered_date)) as check_name,
        cast(null as date) as as_of_date,
        cast(null as int64) as window_days,
        count(distinct format('%s|%s', pupil_id, subject_name)) as n_active_pupil_subjects,
        cast(null as int64) as n_with_any,
        cast(null as int64) as n_with_20_plus,
        cast(null as array<int64>) as quantiles
    from daily
),

final as (
    select * from coverage
    union all
    select * from cadence
    union all
    select * from span
)

select * from final
order by check_name, as_of_date, window_days
