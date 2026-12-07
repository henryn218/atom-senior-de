-- A higher raw mark must never earn a lower scaled score.
-- Returns offending (year, subject, raw mark) rows; reads public reference data only.
with

conversion as (
    select
        test_year,
        subject_code,
        raw_score,
        scaled_score
    from {{ ref('ks2_scaled_score_conversion') }}
    where scaled_score is not null
),

with_previous as (
    select
        test_year,
        subject_code,
        raw_score,
        scaled_score,
        lag(scaled_score) over (
            partition by test_year, subject_code
            order by raw_score
        ) as previous_scaled_score
    from conversion
),

final as (
    select
        test_year,
        subject_code,
        raw_score,
        scaled_score,
        previous_scaled_score
    from with_previous
    where scaled_score < previous_scaled_score
)

select * from final
