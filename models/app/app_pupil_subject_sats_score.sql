{#-
    Latest projected KS2 SATs scaled score per pupil and subject, for the web app.

    Grain: pupil × subject. The headline window only (is_default_window, past_year), as of
    the latest score_date the pupil has in that subject. A narrow, flat copy of
    fct_pupil_subject_sats_score_daily for the production (Postgres) database: the method
    columns stay in the fact. Rebuilt in full each run from the fact's default-window rows.
-#}

with

sats_scores as (

    select
        pupil_id,
        subject_id,
        subject_name,
        score_date,
        scaled_score,
        is_below_test_standard,
        is_low_evidence,
        is_proxy_paper
    from {{ ref('fct_pupil_subject_sats_score_daily') }}
    where is_default_window

),

-- (pupil_id, subject_id, score_date) is unique within one window, so no tie-breaker is needed.
latest_scores as (

    select *
    from sats_scores
    qualify row_number() over (
        partition by pupil_id, subject_id
        order by score_date desc
    ) = 1

),

final as (

    select
        {{ dbt_utils.generate_surrogate_key(['pupil_id', 'subject_id']) }} as pupil_subject_sats_score_id,
        pupil_id,
        subject_id,
        subject_name,
        scaled_score,
        score_date,
        is_below_test_standard,
        is_low_evidence,
        is_proxy_paper
    from latest_scores

)

select
    pupil_subject_sats_score_id,
    pupil_id,
    subject_id,
    subject_name,
    scaled_score,
    score_date,
    is_below_test_standard,
    is_low_evidence,
    is_proxy_paper
from final
