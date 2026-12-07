{#-
    Daily answer counts per pupil and subject, from the believed responses only.

    Believed: the current version of each response (`not is_superseded`) whose sitting and pupil
    are not soft-deleted. Responses with no sitting (`has_sitting = false`) have null sitting
    flags and are kept.

    Deduplicated: a question answered more than once in a sitting (DQ #1) counts once, at its
    latest answer (latest `answered_at`, `response_id` as tie-break). `n_answered`,
    `n_attempted` and `n_correct` count latest answers only; `n_responses` counts every
    believed response, repeats included. A day whose answers were all re-answered later keeps
    a row with `n_answered = 0`.

    Grain: pupil × subject × answered_date × sitting context (has_sitting, session_type,
    sitting_style, year_group_at_sitting). The context columns are kept so marts can apply
    scoring eligibility rules; sum over them for one row per pupil × subject × day.

    Incremental: insert_overwrite on daily answered_date partitions. A new answer can demote an
    answer given up to a sitting's length earlier (47 days, DQ #9), so each run rewrites
    `sitting_lookback_days` (L, default 60) days:
      - normal run: rewrite from L days before the latest day already loaded, anchored to this
        table's own data.
      - backfill run (vars `backfill_start_date`/`backfill_end_date`): rewrite those days
        widened by L on each side.
    Responses are read from L days further on each side, so every sitting that touches a
    rewritten day is ranked on its full history. Holds no history of its own, so
    --full-refresh is safe.
-#}

{%- set lookback_days = var('sitting_lookback_days', 60) -%}
{%- set backfill = get_backfill_window() -%}

{%- if backfill -%}
    {%- set rewrite_start = "date_sub(date '" ~ backfill.start ~ "', interval " ~ lookback_days ~ " day)" -%}
    {%- set rewrite_end = "date_add(date '" ~ backfill.end_exclusive ~ "', interval " ~ lookback_days ~ " day)" -%}
{%- else -%}
    {%- set rewrite_start -%}
        (select date_sub(max(existing.answered_date), interval {{ lookback_days }} day) from {{ this }} as existing)
    {%- endset -%}
    {%- set rewrite_end = none -%}
{%- endif -%}

{#- Days this run rewrites, and the wider range of responses it reads to rank them. -#}
{%- set rewrite_filter -%}
    answered_date >= {{ rewrite_start }}
    {%- if rewrite_end %} and answered_date < {{ rewrite_end }}{% endif -%}
{%- endset -%}
{#- Filters on answered_at, upstream's partition column, so upstream partitions are pruned. -#}
{%- set read_filter -%}
    answered_at >= timestamp(date_sub({{ rewrite_start }}, interval {{ lookback_days }} day))
    {%- if rewrite_end %}
        and answered_at < timestamp(date_add({{ rewrite_end }}, interval {{ lookback_days }} day))
    {%- endif -%}
{%- endset -%}

{{
    config(
        materialized='incremental',
        incremental_strategy='insert_overwrite',
        partition_by={
            'field': 'answered_date',
            'data_type': 'date',
            'granularity': 'day',
        },
        cluster_by=['pupil_id', 'subject_id'],
        on_schema_change='fail',
    )
}}

with

responses as (

    select
        response_id,
        pupil_id,
        session_id,
        question_id,
        subject_id,
        subject_name,
        answered_at,
        answered_date,
        has_sitting,
        session_type,
        sitting_style,
        year_group_at_sitting,
        is_correct,
        is_no_attempt
    from {{ ref('int_responses_enriched') }}
    where
        not is_superseded
        and not coalesce(is_sitting_deleted, false)
        and not coalesce(is_pupil_deleted, false)
        {% if is_incremental() %}
            and {{ read_filter }}
        {% endif %}

),

ranked as (

    select
        *,
        -- Ranked after the believed filter, so a superseded or deleted answer never wins.
        row_number() over (
            partition by session_id, question_id
            order by answered_at desc, response_id desc
        ) = 1 as is_latest_answer
    from responses

),

rewrite_days as (

    select *
    from ranked
    {% if is_incremental() %}
        where {{ rewrite_filter }}
    {% endif %}

),

daily as (

    select
        pupil_id,
        subject_id,
        -- 1:1 with subject_id (DQ profiling), so grouping by it doesn't split rows.
        subject_name,
        answered_date,
        has_sitting,
        session_type,
        sitting_style,
        year_group_at_sitting,
        count(*) as n_responses,
        countif(is_latest_answer) as n_answered,
        countif(is_latest_answer and not is_no_attempt) as n_attempted,
        countif(is_latest_answer and is_correct) as n_correct
    from rewrite_days
    group by
        pupil_id,
        subject_id,
        subject_name,
        answered_date,
        has_sitting,
        session_type,
        sitting_style,
        year_group_at_sitting

),

final as (

    select
        {{ dbt_utils.generate_surrogate_key([
            'pupil_id',
            'subject_id',
            'answered_date',
            'has_sitting',
            'session_type',
            'sitting_style',
            'year_group_at_sitting',
        ]) }} as pupil_subject_daily_id,
        pupil_id,
        subject_id,
        subject_name,
        answered_date,
        has_sitting,
        session_type,
        sitting_style,
        year_group_at_sitting,
        n_responses,
        n_answered,
        n_attempted,
        n_correct
    from daily

)

select
    pupil_subject_daily_id,
    pupil_id,
    subject_id,
    subject_name,
    answered_date,
    has_sitting,
    session_type,
    sitting_style,
    year_group_at_sitting,
    n_responses,
    n_answered,
    n_attempted,
    n_correct
from final
