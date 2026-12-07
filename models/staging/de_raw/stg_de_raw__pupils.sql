with

source as (

    select * from {{ source('de_raw', 'pupils') }}

),

renamed as (

    select
        cast(pupil_id as string) as pupil_id,
        cast(is_deleted as bool) as is_deleted
    from source

)

select * from renamed
