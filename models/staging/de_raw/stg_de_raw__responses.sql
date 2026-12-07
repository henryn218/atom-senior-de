with

source as (

    select * from {{ source('de_raw', 'responses') }}

),

renamed as (

    select
        cast(response_id as string) as response_id,
        cast(pupil_id as string) as pupil_id,
        cast(session_id as string) as session_id,
        cast(session_type as string) as session_type,
        cast(question_id as string) as question_id,
        cast(is_correct as bool) as is_correct,
        cast(is_no_attempt as bool) as is_no_attempt,
        cast(seconds_taken as int64) as seconds_taken,
        cast(question_number as int64) as question_number,
        cast(answered_at as timestamp) as answered_at
    from source

)

select * from renamed
