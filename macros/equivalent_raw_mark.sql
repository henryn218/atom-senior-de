{% macro equivalent_raw_mark(n_correct, n_answered, max_raw_score) %}
    {#-
        The raw mark a pooled % correct would earn on a KS2 paper: round(n_correct / n_answered
        × max_raw_score), halves away from zero. NUMERIC keeps exact halves exact, so the
        rounding is deterministic. Null when n_answered is 0 or null (no evidence).
        Shared by both score facts so they convert identically.
    -#}
    cast(
        round(cast({{ n_correct }} * {{ max_raw_score }} as numeric) / nullif({{ n_answered }}, 0))
        as int64
    )
{%- endmacro %}
