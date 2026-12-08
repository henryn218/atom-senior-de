{#-
    One row per Atom subject, with the KS2 paper it is scaled against.

    Subjects come from the course hierarchy (1:1 subject_id ↔ subject_name, tested). The KS2
    mapping comes from the hand-maintained seed atom_subject_ks2_paper, joined on subject_name.
    Left join: a subject missing from the seed still appears here, and the relationship test
    on subject_name then fails the build until its KS2 paper is decided.
-#}

with

course_hierarchy as (

    select
        question_id,
        subtopic_id,
        topic_id,
        subject_id,
        subject_name
    from {{ ref('stg_de_raw__course_hierarchy') }}

),

subject_papers as (

    select
        subject_name,
        ks2_subject_code,
        is_proxy_paper
    from {{ ref('atom_subject_ks2_paper') }}

),

subjects as (

    select
        subject_id,
        subject_name,
        count(distinct question_id) as n_questions,
        count(distinct topic_id) as n_topics,
        count(distinct subtopic_id) as n_subtopics
    from course_hierarchy
    group by subject_id, subject_name

),

final as (

    select
        subjects.subject_id,
        subjects.subject_name,
        subject_papers.ks2_subject_code,
        subject_papers.is_proxy_paper,
        subject_papers.ks2_subject_code is not null as is_scoreable,
        subjects.n_questions,
        subjects.n_topics,
        subjects.n_subtopics
    from subjects
    left join subject_papers
        on subjects.subject_name = subject_papers.subject_name

)

select
    subject_id,
    subject_name,
    ks2_subject_code,
    is_proxy_paper,
    is_scoreable,
    n_questions,
    n_topics,
    n_subtopics
from final
