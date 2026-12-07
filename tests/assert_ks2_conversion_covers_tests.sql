-- Every test in ks2_scaled_score_tests has exactly one conversion row for each raw mark
-- from 0 to max_raw_score, and every conversion row belongs to a known test
-- (composite relationship + completeness). Reads public reference data only.
with

conversion as (
    select
        test_year,
        subject_code,
        raw_score
    from {{ ref('ks2_scaled_score_conversion') }}
),

tests as (
    select
        test_year,
        subject_code,
        max_raw_score
    from {{ ref('ks2_scaled_score_tests') }}
),

conversion_summary as (
    select
        test_year,
        subject_code,
        min(raw_score) as min_raw_score,
        max(raw_score) as max_raw_score,
        count(*) as n_rows
    from conversion
    group by test_year, subject_code
),

final as (
    select
        coalesce(tests.test_year, conversion_summary.test_year) as test_year,
        coalesce(tests.subject_code, conversion_summary.subject_code) as subject_code,
        tests.max_raw_score as expected_max_raw_score,
        conversion_summary.min_raw_score,
        conversion_summary.max_raw_score,
        conversion_summary.n_rows
    from tests
    full outer join conversion_summary
        on
            tests.test_year = conversion_summary.test_year
            and tests.subject_code = conversion_summary.subject_code
    where
        tests.test_year is null
        or conversion_summary.test_year is null
        or conversion_summary.min_raw_score != 0
        or conversion_summary.max_raw_score != tests.max_raw_score
        or conversion_summary.n_rows != tests.max_raw_score + 1
)

select * from final
