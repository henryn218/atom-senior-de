{#-
    Responses enriched with their sitting, question hierarchy and pupil, **versioned for audit**.
    Enrichment only: no dedupe, no filters, no scoring rules (those live in marts).

    Grain: one row per version of a response (`response_version_id`). The current version of
    each response has `is_superseded = false`. When a response's values change in the source
    (e.g. `is_correct` corrected), the old version is not overwritten: it is soft-deleted
    (`is_superseded = true`, `superseded_at`, `superseded_reason = 'corrected'`) and a new
    version is inserted with its own `ingested_at`. A response that disappears from the source
    is soft-deleted with `superseded_reason = 'removed_from_source'`.

    Incremental: insert_overwrite on daily answered_at partitions. Each run reads the window
    from staging and from this table, and rewrites the window's partitions with:
      carried_forward  : every existing row in the window not superseded by this run
                         (past versions, and current versions whose values are unchanged)
      newly_superseded : current versions that changed or vanished, now flagged
      new_versions     : new responses, and new values of changed responses
    With unchanged staging, the output equals what is already there, so reruns are idempotent.

    Window:
      - normal run: from `responses_lookback_days` (default 3) days before the latest loaded day,
        anchored to this table's own data (not the wall clock), truncated to a day boundary.
      - backfill run (vars `backfill_start_date`/`backfill_end_date`): exactly those days.

    --full-refresh is ignored unless `allow_audit_full_refresh: true` is also passed, because it
    rebuilds from staging and discards all superseded versions.
-#}

{%- set business_columns = [
    'response_id', 'pupil_id', 'session_id', 'question_id', 'question_number',
    'is_correct', 'is_no_attempt', 'seconds_taken', 'answered_at', 'answered_date',
    'subject_id', 'subject_name', 'topic_id', 'subtopic_id', 'atom_id',
    'has_sitting', 'assessment_id', 'session_type', 'sitting_style', 'year_group_at_sitting',
    'total_questions', 'is_sitting_complete', 'is_sitting_deleted',
    'sitting_started_at', 'sitting_finished_at', 'is_pupil_deleted',
] -%}
{%- set version_columns = ['record_hash', 'ingested_at', 'is_superseded', 'superseded_at', 'superseded_reason'] -%}
{%- set all_columns = ['response_version_id'] + business_columns + version_columns -%}

{#- One timestamp per dbt invocation: every version written by this run shares it. -#}
{%- set run_ts_literal = "'" ~ run_started_at.isoformat() ~ "'" -%}

{%- set backfill = get_backfill_window() -%}
{%- set window_filter -%}
    {%- if backfill -%}
        answered_at >= timestamp('{{ backfill.start }}')
        and answered_at < timestamp('{{ backfill.end_exclusive }}')
    {%- else -%}
        answered_at >= (
            select
                timestamp_sub(
                    timestamp_trunc(max(existing.answered_at), day),
                    interval {{ var('responses_lookback_days', 3) }} day
                )
            from {{ this }} as existing
            where not existing.is_superseded
        )
    {%- endif -%}
{%- endset -%}

{{
    config(
        materialized='incremental',
        incremental_strategy='insert_overwrite',
        partition_by={
            'field': 'answered_at',
            'data_type': 'timestamp',
            'granularity': 'day',
        },
        cluster_by=['pupil_id', 'subject_id'],
        on_schema_change='fail',
        full_refresh=(none if var('allow_audit_full_refresh', false) else false),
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
    {% if is_incremental() %}
        where {{ window_filter }}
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

enriched as (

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

),

-- Fingerprint of every enriched value: a new version is written when any of them changes.
hashed as (

    select
        {% for column in business_columns -%}
            {{ column }},
        {% endfor -%}
        {{ dbt_utils.generate_surrogate_key(business_columns) }} as record_hash
    from enriched

),

{% if is_incremental() %}

    -- Every version already stored for the window, current and superseded.
    existing_versions as (

        select
        {% for column in all_columns -%}
                {{ column }}{{ "," if not loop.last }}
        {% endfor %}
        from {{ this }}
        where {{ window_filter }}

    ),

    current_versions as (

        select
        {% for column in all_columns -%}
                {{ column }}{{ "," if not loop.last }}
        {% endfor %}
        from existing_versions
        where not is_superseded

    ),

    -- New responses, and new values of responses whose current version differs.
    new_versions as (

        select
            {{ dbt_utils.generate_surrogate_key(['hashed.response_id', run_ts_literal]) }} as response_version_id,
            {% for column in business_columns -%}
                hashed.{{ column }},
            {% endfor -%}
            hashed.record_hash,
            timestamp({{ run_ts_literal }}) as ingested_at,
            false as is_superseded,
            cast(null as timestamp) as superseded_at,
            cast(null as string) as superseded_reason
        from hashed
        left join current_versions
            on hashed.response_id = current_versions.response_id
        where
            current_versions.response_id is null
            or current_versions.record_hash != hashed.record_hash

    ),

    -- Current versions that changed or vanished from the source: soft-deleted, never dropped.
    newly_superseded as (

        select
            current_versions.response_version_id,
            {% for column in business_columns -%}
                current_versions.{{ column }},
            {% endfor -%}
            current_versions.record_hash,
            current_versions.ingested_at,
            true as is_superseded,
            timestamp({{ run_ts_literal }}) as superseded_at,
            if(hashed.response_id is null, 'removed_from_source', 'corrected') as superseded_reason
        from current_versions
        left join hashed
            on current_versions.response_id = hashed.response_id
        where
            hashed.response_id is null
            or hashed.record_hash != current_versions.record_hash

    ),

    -- Everything else already stored: past versions, and current versions that are unchanged.
    carried_forward as (

        select
        {% for column in all_columns -%}
                existing_versions.{{ column }}{{ "," if not loop.last }}
        {% endfor %}
        from existing_versions
        left join newly_superseded
            on existing_versions.response_version_id = newly_superseded.response_version_id
        where newly_superseded.response_version_id is null

    ),

    final as (

        select * from carried_forward
        union all
        select * from newly_superseded
        union all
        select * from new_versions

    )

{% else %}

    -- First build: every response gets its first version.
    final as (

        select
            {{ dbt_utils.generate_surrogate_key(['response_id', run_ts_literal]) }} as response_version_id,
            {% for column in business_columns -%}
                {{ column }},
            {% endfor -%}
            record_hash,
            timestamp({{ run_ts_literal }}) as ingested_at,
            false as is_superseded,
            cast(null as timestamp) as superseded_at,
            cast(null as string) as superseded_reason
        from hashed

    )

{% endif %}

select * from final
