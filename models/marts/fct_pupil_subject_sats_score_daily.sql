{#-
    Projected KS2 SATs scaled score per pupil and subject, for each trailing window, on every
    day the pupil answered eligible questions in that subject (README, "SATs scaling method").

    Grain: pupil × subject × score_date × score_window. The score on score_date is as of the
    end of that day: a window of N days covers answers on score_date − N + 1 .. score_date.

    Method:
      1. Eligible daily counts: known sitting; non-survey summative, mock or entrance exam;
         year group 1–6. Repeat answers are already deduplicated in int_pupil_subject_daily.
      2. Subjects mapped to a KS2 paper (seed atom_subject_ks2_paper); Wellbeing and Screeners
         drop out.
      3. Running sums of n_answered and n_correct over each window in `sats_score_windows`
         (one RANGE frame per window: the frame offset must be a literal).
      4. Pooled % correct → equivalent raw mark on the KS2 paper → GOV.UK scaled score for
         `ks2_reference_year`. Marks with no scaled score (working below the test standard)
         are reported as 80 with is_below_test_standard.

    Incremental: insert_overwrite on daily score_date partitions. A changed daily count on day d
    changes scores on d .. d + max_window − 1, and the daily model rewrites
    `sitting_lookback_days` (L) days, so:
      - normal run: rewrite from L days before the latest score_date already loaded.
      - backfill run: rewrite backfill_start − L .. backfill_end + L + max_window − 1.
    Daily counts are read from max_window − 1 days before the rewrite start, so every running
    sum sees its whole window. A pure function of the daily model and the vars: holds no
    history of its own, so --full-refresh is safe.
-#}

{%- set windows = var('sats_score_windows') -%}
{%- set max_window_days = windows | map(attribute='days') | max -%}
{%- set lookback_days = var('sitting_lookback_days', 60) -%}
{%- set backfill = get_backfill_window() -%}

{%- if backfill -%}
    {%- set rewrite_start = "date_sub(date '" ~ backfill.start ~ "', interval " ~ lookback_days ~ " day)" -%}
    {%- set rewrite_end = "date_add(date '" ~ backfill.end_exclusive ~ "', interval "
        ~ (lookback_days + max_window_days - 1) ~ " day)" -%}
{%- else -%}
    {%- set rewrite_start -%}
        (select date_sub(max(existing.score_date), interval {{ lookback_days }} day) from {{ this }} as existing)
    {%- endset -%}
    {%- set rewrite_end = none -%}
{%- endif -%}

{#- Score days this run rewrites, and the wider range of daily counts it reads. -#}
{%- set rewrite_filter -%}
    score_date >= {{ rewrite_start }}
    {%- if rewrite_end %} and score_date < {{ rewrite_end }}{% endif -%}
{%- endset -%}
{%- set read_filter -%}
    answered_date >= date_sub({{ rewrite_start }}, interval {{ max_window_days - 1 }} day)
    {%- if rewrite_end %} and answered_date < {{ rewrite_end }}{% endif -%}
{%- endset -%}

{{
    config(
        materialized='incremental',
        incremental_strategy='insert_overwrite',
        partition_by={
            'field': 'score_date',
            'data_type': 'date',
            'granularity': 'day',
        },
        cluster_by=['pupil_id', 'subject_id'],
        on_schema_change='fail',
    )
}}

with

pupil_subject_daily as (

    select
        pupil_id,
        subject_id,
        subject_name,
        answered_date,
        n_answered,
        n_correct
    from {{ ref('int_pupil_subject_daily') }}
    where
        has_sitting
        and (
            (session_type = 'summative_assessment' and sitting_style != 'survey')
            or session_type in ('mock_session', 'entrance_exam')
        )
        and year_group_at_sitting between 1 and 6
        {% if is_incremental() %}
            and {{ read_filter }}
        {% endif %}

),

subject_papers as (

    select
        subject_name,
        ks2_subject_code,
        is_proxy_paper
    from {{ ref('atom_subject_ks2_paper') }}
    where ks2_subject_code is not null

),

ks2_tests as (

    select
        subject_code,
        max_raw_score
    from {{ ref('ks2_scaled_score_tests') }}
    where test_year = {{ var('ks2_reference_year') }}

),

ks2_conversion as (

    select
        subject_code,
        raw_score,
        scaled_score
    from {{ ref('ks2_scaled_score_conversion') }}
    where test_year = {{ var('ks2_reference_year') }}

),

-- One row per pupil × scored subject × day, summed over the sitting context.
eligible_daily as (

    select
        pupil_subject_daily.pupil_id,
        pupil_subject_daily.subject_id,
        pupil_subject_daily.subject_name,
        pupil_subject_daily.answered_date,
        subject_papers.ks2_subject_code,
        subject_papers.is_proxy_paper,
        sum(pupil_subject_daily.n_answered) as n_answered_on_day,
        sum(pupil_subject_daily.n_correct) as n_correct_on_day
    from pupil_subject_daily
    inner join subject_papers
        on pupil_subject_daily.subject_name = subject_papers.subject_name
    group by
        pupil_subject_daily.pupil_id,
        pupil_subject_daily.subject_id,
        pupil_subject_daily.subject_name,
        pupil_subject_daily.answered_date,
        subject_papers.ks2_subject_code,
        subject_papers.is_proxy_paper

),

windowed as (

    {% for window in windows %}
        select
            pupil_id,
            subject_id,
            subject_name,
            ks2_subject_code,
            is_proxy_paper,
            answered_date as score_date,
            n_answered_on_day,
            '{{ window.name }}' as score_window,
            {{ window.days }} as window_days,
            {{ window.is_default }} as is_default_window,
            date_sub(answered_date, interval {{ window.days - 1 }} day) as window_start_date,
            sum(n_answered_on_day) over (
                partition by pupil_id, subject_id
                order by unix_date(answered_date)
                range between {{ window.days - 1 }} preceding and current row
            ) as n_answered,
            sum(n_correct_on_day) over (
                partition by pupil_id, subject_id
                order by unix_date(answered_date)
                range between {{ window.days - 1 }} preceding and current row
            ) as n_correct
        from eligible_daily
        {% if not loop.last %}union all{% endif %}
    {% endfor %}

),

-- Score only days the pupil answered in the subject, and only the days this run rewrites.
score_days as (

    select *
    from windowed
    where
        n_answered_on_day > 0
        {% if is_incremental() %}
            and {{ rewrite_filter }}
        {% endif %}

),

scored as (

    select
        score_days.*,
        ks2_tests.max_raw_score,
        -- NUMERIC keeps exact halves exact, so round() (halves away from zero) is deterministic.
        cast(
            round(cast(score_days.n_correct * ks2_tests.max_raw_score as numeric) / score_days.n_answered)
            as int64
        ) as equivalent_raw_mark
    from score_days
    inner join ks2_tests
        on score_days.ks2_subject_code = ks2_tests.subject_code

),

converted as (

    select
        scored.*,
        ks2_conversion.scaled_score as table_scaled_score
    from scored
    left join ks2_conversion
        on
            scored.ks2_subject_code = ks2_conversion.subject_code
            and scored.equivalent_raw_mark = ks2_conversion.raw_score

),

final as (

    select
        {{ dbt_utils.generate_surrogate_key([
            'pupil_id',
            'subject_id',
            'score_date',
            'score_window',
        ]) }} as pupil_subject_score_id,
        pupil_id,
        subject_id,
        subject_name,
        score_date,
        score_window,
        window_days,
        is_default_window,
        window_start_date,
        n_answered,
        n_correct,
        n_correct / n_answered as pct_correct,
        ks2_subject_code,
        is_proxy_paper,
        {{ var('ks2_reference_year') }} as conversion_table_year,
        max_raw_score,
        equivalent_raw_mark,
        -- Below the lowest scaled mark, report the floor of the range rather than null.
        coalesce(table_scaled_score, 80) as scaled_score,
        table_scaled_score is null as is_below_test_standard,
        n_answered < {{ var('sats_low_evidence_threshold') }} as is_low_evidence
    from converted

)

select
    pupil_subject_score_id,
    pupil_id,
    subject_id,
    subject_name,
    score_date,
    score_window,
    window_days,
    is_default_window,
    window_start_date,
    n_answered,
    n_correct,
    pct_correct,
    ks2_subject_code,
    is_proxy_paper,
    conversion_table_year,
    max_raw_score,
    equivalent_raw_mark,
    scaled_score,
    is_below_test_standard,
    is_low_evidence
from final
