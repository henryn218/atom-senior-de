{#-
    One row per response, enriched with its sitting, question hierarchy and pupil.
    Enrichment only: no dedupe, no filters, no scoring rules (those live in marts).

    Incremental: insert_overwrite on daily answered_at partitions. Two modes:

    - Normal run: rebuilds the last `responses_lookback_days` days (default 3) before
      the latest day already loaded. The window is anchored to the table's own
      max(answered_at), not the wall clock, and truncated to a day boundary so that
      whole partitions are replaced. Only days that have rows in the window are
      replaced (dynamic partitions).

    - Backfill run (vars `backfill_start_date` and `backfill_end_date`, inclusive):
      reloads exactly those days. The days are passed as static `partitions`, so every
      listed day is cleared and rewritten, including days that are now empty.

    A first build or --full-refresh ignores both and loads everything.
-#}

{%- set backfill_days = get_backfill_days() -%}
{%- set backfill_partitions = [] -%}
{%- for day in backfill_days -%}
    {%- do backfill_partitions.append("timestamp('" ~ day ~ "')") -%}
{%- endfor -%}

{{
    config(
        materialized='incremental',
        incremental_strategy='insert_overwrite',
        partition_by={
            'field': 'answered_at',
            'data_type': 'timestamp',
            'granularity': 'day',
        },
        partitions=(backfill_partitions if backfill_partitions else none),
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
        question_number,
        is_correct,
        is_no_attempt,
        seconds_taken,
        answered_at
    from {{ ref('stg_de_raw__responses') }}

    {% if is_incremental() and backfill_days %}
        -- backfill: exactly the requested days
        where
            answered_at >= timestamp('{{ backfill_days[0] }}')
            and answered_at < timestamp_add(timestamp('{{ backfill_days[-1] }}'), interval 1 day)
    {% elif is_incremental() %}
        -- normal run: lookback window before the latest loaded day
        where answered_at >= (
            select
                timestamp_sub(
                    timestamp_trunc(max(existing.answered_at), day),
                    interval {{ var('responses_lookback_days', 3) }} day
                )
            from {{ this }} as existing
        )
    {% endif %}

),

sittings as (

    select
        session_id,
        assessment_id,
        session_type,
        style,
        year_group_at_sitting,
        total_questions,
        is_complete,
        is_deleted,
        started_at,
        finished_at
    from {{ ref('stg_de_raw__assessment_sittings') }}

),

hierarchy as (

    select
        question_id,
        atom_id,
        subtopic_id,
        topic_id,
        subject_id,
        subject_name
    from {{ ref('stg_de_raw__course_hierarchy') }}

),

pupils as (

    select
        pupil_id,
        is_deleted
    from {{ ref('stg_de_raw__pupils') }}

),

final as (

    select
        -- response
        responses.response_id,
        responses.pupil_id,
        responses.session_id,
        responses.question_id,
        responses.question_number,
        responses.is_correct,
        responses.is_no_attempt,
        responses.seconds_taken,
        responses.answered_at,
        date(responses.answered_at) as answered_date,

        -- question hierarchy
        hierarchy.subject_id,
        hierarchy.subject_name,
        hierarchy.topic_id,
        hierarchy.subtopic_id,
        hierarchy.atom_id,

        -- sitting (null when the response has no matching sitting)
        sittings.session_id is not null as has_sitting,
        sittings.assessment_id,
        sittings.session_type,
        sittings.style as sitting_style,
        sittings.year_group_at_sitting,
        sittings.total_questions,
        sittings.is_complete as is_sitting_complete,
        sittings.is_deleted as is_sitting_deleted,
        sittings.started_at as sitting_started_at,
        sittings.finished_at as sitting_finished_at,

        -- pupil
        pupils.is_deleted as is_pupil_deleted

    from responses
    left join sittings
        on responses.session_id = sittings.session_id
    left join hierarchy
        on responses.question_id = hierarchy.question_id
    left join pupils
        on responses.pupil_id = pupils.pupil_id

)

select * from final
