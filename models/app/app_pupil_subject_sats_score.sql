{#-
    Current projected KS2 SATs scaled score for every pupil, in every scoreable subject, for
    the web app.

    Grain: pupil × scoreable subject, always one row each. The headline window only
    (is_default_window, past_year) from fct_pupil_subject_sats_score, as of its as_of_date.
    A pupil-subject with no eligible answers in the window has a row with has_evidence = false
    and a null score ("no score yet"). A narrow, flat copy for the production (Postgres)
    database: the method columns stay in the fact. Rebuilt in full each run.
-#}

with

sats_scores as (

    select
        pupil_id,
        subject_id,
        subject_name,
        as_of_date,
        has_evidence,
        scaled_score,
        last_evidence_date,
        is_below_test_standard,
        is_low_evidence,
        is_proxy_paper
    from {{ ref('fct_pupil_subject_sats_score') }}
    where is_default_window

),

final as (

    select
        {{ dbt_utils.generate_surrogate_key(['pupil_id', 'subject_id']) }} as pupil_subject_sats_score_id,
        pupil_id,
        subject_id,
        subject_name,
        as_of_date,
        has_evidence,
        scaled_score,
        last_evidence_date,
        is_below_test_standard,
        is_low_evidence,
        is_proxy_paper
    from sats_scores

)

select
    pupil_subject_sats_score_id,
    pupil_id,
    subject_id,
    subject_name,
    as_of_date,
    has_evidence,
    scaled_score,
    last_evidence_date,
    is_below_test_standard,
    is_low_evidence,
    is_proxy_paper
from final
