{% macro get_backfill_window() %}
    {#-
        The day range to reload in a backfill run, from the vars `backfill_start_date` and
        `backfill_end_date` (inclusive, 'YYYY-MM-DD', UTC days).

        Returns none when neither var is set (a normal incremental run). Otherwise returns
        {'start': 'YYYY-MM-DD', 'end_exclusive': 'YYYY-MM-DD'}, a half-open range ready for
        `answered_at >= timestamp(start) and answered_at < timestamp(end_exclusive)`.

        Fails at compile time if only one var is set, a date doesn't parse, or the end is
        before the start, so a bad backfill never runs. Shared so that every daily-partitioned
        incremental model backfills the same way:
            dbt build -s int_responses_enriched+ \
              --vars '{backfill_start_date: "2026-03-01", backfill_end_date: "2026-03-31"}'
    -#}

    {%- set start_var = var('backfill_start_date', none) -%}
    {%- set end_var = var('backfill_end_date', none) -%}

    {%- if start_var is none and end_var is none -%}
        {{ return(none) }}
    {%- endif -%}

    {%- if start_var is none or end_var is none -%}
        {{ exceptions.raise_compiler_error(
            "Backfill needs both backfill_start_date and backfill_end_date (got start="
            ~ start_var ~ ", end=" ~ end_var ~ ")."
        ) }}
    {%- endif -%}

    {%- set start_date = modules.datetime.datetime.strptime(start_var | string, '%Y-%m-%d').date() -%}
    {%- set end_date = modules.datetime.datetime.strptime(end_var | string, '%Y-%m-%d').date() -%}

    {%- if end_date < start_date -%}
        {{ exceptions.raise_compiler_error(
            "backfill_end_date (" ~ end_date ~ ") is before backfill_start_date (" ~ start_date ~ ")."
        ) }}
    {%- endif -%}

    {{ return({
        'start': start_date.isoformat(),
        'end_exclusive': (end_date + modules.datetime.timedelta(days=1)).isoformat(),
    }) }}

{% endmacro %}
