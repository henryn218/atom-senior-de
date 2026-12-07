{#-
    Build every model into the target dataset (the candidate's personal dataset),
    ignoring any custom schema config. This avoids dbt creating `<dataset>_<custom>`
    datasets we do not have permission to create.
-#}
{% macro generate_schema_name(custom_schema_name, node) -%}
    {{ target.schema }}
{%- endmacro %}
