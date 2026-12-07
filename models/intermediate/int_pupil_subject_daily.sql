{#-
    Daily answer counts per pupil and subject, from the believed responses only.

    Believed: the current version of each response (`not is_superseded`) whose sitting and pupil
    are not soft-deleted. Responses with no sitting (`has_sitting = false`) have null sitting
    flags and are kept.

    Grain: pupil × subject × answered_date × sitting context (has_sitting, session_type,
    sitting_style, year_group_at_sitting). The context columns are kept so marts can apply
    scoring eligibility rules; sum over them for one row per pupil × subject × day.
    No dedupe of repeat answers and no eligibility filters: those are mart decisions.

    Incremental: insert_overwrite on daily answered_date partitions. Each run recomputes whole
    days from int_responses_enriched, so reruns are idempotent. Window:
      - normal run: from `responses_lookback_days` (default 3) days before the latest day
        already loaded, anchored to this table's own data (same lookback as upstream).
      - backfill run (vars `backfill_start_date`/`backfill_end_date`): exactly those days.
    Holds no history of its own, so --full-refresh is safe.
-#}

{%- set backfill = get_backfill_window() -%}
{#- Filters on answered_at, upstream's partition column, so upstream partitions are pruned. -#}
{%- set window_filter -%}
    {%- if backfill -%}
        answered_at >= timestamp('{{ backfill.start }}')
        and answered_at < timestamp('{{ backfill.end_exclusive }}')
    {%- else -%}
        answered_at >= (
            select
                timestamp(
                    date_sub(
                        max(existing.answered_date),
                        interval {{ var('responses_lookback_days', 3) }} day
                    )
                )
            from {{ this }} as existing
        )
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
        pupil_id,
        subject_id,
        subject_name,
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
        and {{ window_filter }}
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
        count(*) as n_answered,
        countif(not is_no_attempt) as n_attempted,
        countif(is_correct) as n_correct
    from responses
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
    n_answered,
    n_attempted,
    n_correct
from final
