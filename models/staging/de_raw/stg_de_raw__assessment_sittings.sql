with

source as (

    select * from {{ source('de_raw', 'assessment_sittings') }}

),

renamed as (

    select
        cast(session_id as string) as session_id,
        cast(pupil_id as string) as pupil_id,
        cast(assessment_id as string) as assessment_id,
        cast(session_type as string) as session_type,
        cast(style as string) as style,
        cast(year_group_at_sitting as int64) as year_group_at_sitting,
        cast(total_questions as int64) as total_questions,
        cast(is_complete as bool) as is_complete,
        cast(is_deleted as bool) as is_deleted,
        cast(started_at as timestamp) as started_at,
        cast(finished_at as timestamp) as finished_at
    from source

)

select * from renamed
