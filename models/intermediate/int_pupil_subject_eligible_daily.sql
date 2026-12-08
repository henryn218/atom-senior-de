{#-
    Daily answer counts per pupil and scoreable subject that count towards a SATs score
    (README, "SATs scaling method"). The one place the eligibility rules live: both score
    facts read this.

    Eligible: known sitting; non-survey summative, mock or entrance exam; year group 1–6.
    Repeat answers are already deduplicated in int_pupil_subject_daily. Subjects are mapped to
    a KS2 paper (seed atom_subject_ks2_paper); Wellbeing and Screeners have none and drop out.

    Grain: pupil × scoreable subject × answered_date, summed over the sitting context.

    A view: filters on answered_date pass through to int_pupil_subject_daily's daily
    partitions, so readers pay only for the days they ask for.
-#}

with

pupil_subject_daily as (

    select
        pupil_id,
        subject_id,
        subject_name,
        answered_date,
        n_answered,
        n_correct
    from {{ ref('int_pupil_subject_daily') }}
    where
        has_sitting
        and (
            (session_type = 'summative_assessment' and sitting_style != 'survey')
            or session_type in ('mock_session', 'entrance_exam')
        )
        and year_group_at_sitting between 1 and 6

),

subject_papers as (

    select
        subject_name,
        ks2_subject_code,
        is_proxy_paper
    from {{ ref('atom_subject_ks2_paper') }}
    where ks2_subject_code is not null

),

eligible_daily as (

    select
        pupil_subject_daily.pupil_id,
        pupil_subject_daily.subject_id,
        pupil_subject_daily.subject_name,
        pupil_subject_daily.answered_date,
        subject_papers.ks2_subject_code,
        subject_papers.is_proxy_paper,
        sum(pupil_subject_daily.n_answered) as n_answered,
        sum(pupil_subject_daily.n_correct) as n_correct
    from pupil_subject_daily
    inner join subject_papers
        on pupil_subject_daily.subject_name = subject_papers.subject_name
    group by
        pupil_subject_daily.pupil_id,
        pupil_subject_daily.subject_id,
        pupil_subject_daily.subject_name,
        pupil_subject_daily.answered_date,
        subject_papers.ks2_subject_code,
        subject_papers.is_proxy_paper

),

final as (

    select
        {{ dbt_utils.generate_surrogate_key([
            'pupil_id',
            'subject_id',
            'answered_date',
        ]) }} as pupil_subject_eligible_daily_id,
        pupil_id,
        subject_id,
        subject_name,
        answered_date,
        ks2_subject_code,
        is_proxy_paper,
        n_answered,
        n_correct
    from eligible_daily

)

select
    pupil_subject_eligible_daily_id,
    pupil_id,
    subject_id,
    subject_name,
    answered_date,
    ks2_subject_code,
    is_proxy_paper,
    n_answered,
    n_correct
from final
