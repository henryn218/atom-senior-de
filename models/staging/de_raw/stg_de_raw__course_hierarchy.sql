with

source as (

    select * from {{ source('de_raw', 'course_hierarchy') }}

),

renamed as (

    select
        cast(question_id as string) as question_id,
        cast(atom_id as string) as atom_id,
        cast(subtopic_id as string) as subtopic_id,
        cast(topic_id as string) as topic_id,
        cast(subject_id as string) as subject_id,
        cast(subject_name as string) as subject_name
    from source

)

select * from renamed
