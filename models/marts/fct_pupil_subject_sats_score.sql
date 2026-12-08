{#-
    Projected KS2 SATs scaled score for every pupil, in every scoreable subject, for each
    trailing window, as of one date (README, "SATs scaling method").

    Grain: pupil × scoreable subject × score_window, as of as_of_date. Complete by
    construction: the rows come from a spine of every non-deleted pupil (dim_pupils) × every
    scoreable subject (dim_subjects) × every window in `sats_score_windows`, and the evidence
    is left-joined onto it. A pupil-subject with no eligible answers in a window keeps its row,
    with has_evidence = false and a null score: "no score yet", not an invented one.

    as_of_date: the var `sats_as_of_date` ('YYYY-MM-DD') if set, so a score can be recomputed
    as it stood on any date; otherwise the latest score_date in fct_pupil_subject_sats_score_daily.
    Never the wall clock, so two runs on the same data give the same rows.

    Exact window sums: a window of N days covers eligible answers on as_of_date − N + 1 ..
    as_of_date, summed from int_pupil_subject_eligible_daily. Evidence older than the window
    drops out rather than being carried forward. Conversion is the same as the daily fact's.

    A table, rebuilt each run. It reads at most max_window days of daily counts (one row per
    pupil × subject × active day), never responses, and writes pupils × subjects × windows rows.
-#}

{%- set windows = var('sats_score_windows') -%}
{%- set max_window_days = windows | map(attribute='days') | max -%}
{%- set as_of_var = var('sats_as_of_date', none) -%}

{%- if as_of_var -%}
    {%- set as_of_date = "date '" ~ as_of_var ~ "'" -%}
{%- else -%}
    {%- set as_of_date -%}
        (select max(score_date) from {{ ref('fct_pupil_subject_sats_score_daily') }})
    {%- endset -%}
{%- endif -%}

with

pupils as (

    select pupil_id
    from {{ ref('dim_pupils') }}
    where not is_deleted

),

subjects as (

    select
        subject_id,
        subject_name,
        ks2_subject_code,
        is_proxy_paper
    from {{ ref('dim_subjects') }}
    where is_scoreable

),

eligible_daily as (

    select
        pupil_id,
        subject_id,
        answered_date,
        n_answered,
        n_correct
    from {{ ref('int_pupil_subject_eligible_daily') }}
    where
        answered_date > date_sub({{ as_of_date }}, interval {{ max_window_days }} day)
        and answered_date <= {{ as_of_date }}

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

windows as (

    {% for window in windows %}
        select
            '{{ window.name }}' as score_window,
            {{ window.days }} as window_days,
            {{ window.is_default }} as is_default_window,
            {{ as_of_date }} as as_of_date,
            date_sub({{ as_of_date }}, interval {{ window.days - 1 }} day) as window_start_date
        {% if not loop.last %}union all{% endif %}
    {% endfor %}

),

-- Evidence per pupil × subject × window: every eligible day inside the window.
window_evidence as (

    select
        eligible_daily.pupil_id,
        eligible_daily.subject_id,
        windows.score_window,
        sum(eligible_daily.n_answered) as n_answered,
        sum(eligible_daily.n_correct) as n_correct,
        max(if(eligible_daily.n_answered > 0, eligible_daily.answered_date, null)) as last_evidence_date
    from eligible_daily
    inner join windows
        on eligible_daily.answered_date between windows.window_start_date and windows.as_of_date
    group by
        eligible_daily.pupil_id,
        eligible_daily.subject_id,
        windows.score_window

),

-- One row for every pupil × scoreable subject × window, whether or not there is evidence.
spine as (

    select
        pupils.pupil_id,
        subjects.subject_id,
        subjects.subject_name,
        subjects.ks2_subject_code,
        subjects.is_proxy_paper,
        windows.score_window,
        windows.window_days,
        windows.is_default_window,
        windows.as_of_date,
        windows.window_start_date
    from pupils
    cross join subjects
    cross join windows

),

with_evidence as (

    select
        spine.*,
        window_evidence.last_evidence_date,
        coalesce(window_evidence.n_answered, 0) as n_answered,
        coalesce(window_evidence.n_correct, 0) as n_correct,
        coalesce(window_evidence.n_answered, 0) > 0 as has_evidence
    from spine
    left join window_evidence
        on
            spine.pupil_id = window_evidence.pupil_id
            and spine.subject_id = window_evidence.subject_id
            and spine.score_window = window_evidence.score_window

),

scored as (

    select
        with_evidence.*,
        ks2_tests.max_raw_score,
        -- Null when there is no evidence (n_answered = 0).
        {{ equivalent_raw_mark('with_evidence.n_correct', 'with_evidence.n_answered', 'ks2_tests.max_raw_score') }}
            as equivalent_raw_mark
    from with_evidence
    -- Left join, so a missing conversion table can't drop spine rows (not_null tests catch it).
    left join ks2_tests
        on with_evidence.ks2_subject_code = ks2_tests.subject_code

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
            'score_window',
        ]) }} as pupil_subject_window_score_id,
        pupil_id,
        subject_id,
        subject_name,
        score_window,
        window_days,
        is_default_window,
        as_of_date,
        window_start_date,
        has_evidence,
        last_evidence_date,
        n_answered,
        n_correct,
        if(has_evidence, n_correct / n_answered, null) as pct_correct,
        ks2_subject_code,
        is_proxy_paper,
        {{ var('ks2_reference_year') }} as conversion_table_year,
        max_raw_score,
        equivalent_raw_mark,
        -- Below the lowest scaled mark, report the floor of the range; no evidence, no score.
        if(has_evidence, coalesce(table_scaled_score, 80), null) as scaled_score,
        if(has_evidence, table_scaled_score is null, null) as is_below_test_standard,
        n_answered < {{ var('sats_low_evidence_threshold') }} as is_low_evidence
    from converted

)

select
    pupil_subject_window_score_id,
    pupil_id,
    subject_id,
    subject_name,
    score_window,
    window_days,
    is_default_window,
    as_of_date,
    window_start_date,
    has_evidence,
    last_evidence_date,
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
