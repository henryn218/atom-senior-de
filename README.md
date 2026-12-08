# Atom Learning: pupil SATs scores (Data Engineer take-home)

## Overview

This project projects a KS2 SATs score (80–120) for every pupil in every scoreable Atom subject, from their answers to Atom assessments. Every pupil × subject has a row; where a pupil has no eligible answers in a subject (DQ #12 below), the row says so (`has_evidence = false`) and the score is null rather than invented. It is a dbt project on BigQuery that reads the four raw tables in `de_raw` (responses, sittings, pupils, course hierarchy) and writes to a personal dataset.

**How a score is made.** For each pupil and subject, take the share of eligible questions answered correctly over a trailing window (past year by default; past 6 and 3 months as well). Map the subject to the nearest KS2 paper (reading, GPS or maths). Turn the % into an equivalent raw mark on that paper, and look it up in the 2026 GOV.UK raw-to-scaled conversion table. The score is a projection, "what this pupil would score on the KS2 paper if they did as well as they do on Atom", not a measured result. Flags mark scores below the test standard, scores built on fewer than 20 questions, and subjects scored on a proxy paper (Science, Verbal and Non-Verbal Reasoning).

**What is built.**

- **Staging** views, 1:1 with the raw tables.
- **Intermediate** incremental models: every response enriched with its sitting, subject and pupil, kept as an audit trail of versions rather than overwritten. These are then collapsed to deduplicated daily counts per pupil and subject.
- **Marts:** `fct_pupil_subject_sats_score` has a row for every pupil × scoreable subject × window as of one date (re-buildable for any date), built on a `dim_pupils` × `dim_subjects` spine.
- **App:** `app_pupil_subject_sats_score` is a narrow, contract-enforced table with exactly one row per pupil × scoreable subject (the headline `past_year` score, or "no score yet"), ready to move into the production database. A test fails the build if any pair is missing.
- **Seeds:** the GOV.UK 2024–2026 conversion tables (fetched and validated by a script) and the Atom subject → KS2 paper mapping.

Every model is re-runnable (the same inputs give the same rows), partitioned by event date and clustered on pupil and subject, and incremental with a documented lookback window, so it scales as `responses` grows past 100m rows.

## The assignment tasks

The three tasks in the brief each have their own document in [`docs/`](docs/):

| Task | Document |
|---|---|
| 1. Map % correct onto the KS2 scaled-score range | [`docs/01-scoring-methodology.md`](docs/01-scoring-methodology.md): eligibility rules, subject → paper mapping, scoring windows, conversion, confidence flags, and the GOV.UK reference data |
| 2. Design tables that are re-runnable, point-in-time, scalable and app-ready | [`docs/02-models.md`](docs/02-models.md): layers, lineage diagram, every model's grain and materialisation, the audit trail, incremental design, backfills and scaling |
| 3. Explain how GCSE results could be predicted from primary-school work | [`docs/03-gcse-prediction.md`](docs/03-gcse-prediction.md) |

This README keeps setup, the data quality issues, assumptions and next steps, which the documents refer back to.

## Setup

```bash
uv sync                                   # Python deps (dbt-core, dbt-bigquery, sqlfluff)
cp .env.example .env                      # set DBT_BQ_DATASET to your personal dataset
set -a; source .env; set +a
gcloud auth application-default login     # dbt authenticates via ADC (oauth)
uv run dbt deps
uv run dbt debug
uv run dbt build
```

## Data quality issues

Profiled with the aggregate-only queries in [`analyses/`](analyses/) (`profile_01`–`profile_09`), run against `de_raw` on 2026-12-07. To re-run one, compile it with `dbt compile -s <name>`, then run `bq query --use_legacy_sql=false --location=europe-west2 < target/compiled/atom_sats/analyses/<name>.sql`. The docs refer to these issues as "DQ #n". Staging tests set to `severity: warn` flag the known issues without failing the build.

**Clean.** No exact duplicate rows. Primary keys are unique and non-null: `response_id`, `session_id`, `pupil_id`, and `question_id` in `course_hierarchy`, which has one row per question with exactly one atom → subtopic → topic → subject. Subject labels have no variants: 7 subjects, each with a 1:1 `subject_id`↔`subject_name`. Every response points to a known pupil and question, and every sitting points to a known pupil. No rows are soft-deleted (`is_deleted` is false everywhere). No response has `is_correct` and `is_no_attempt` both true. No nulls apart from those listed below.

| # | Issue | Size | Decision |
|---|---|---|---|
| 1 | **Same question answered more than once in a sitting.** Each repeat has its own `response_id` and the same `question_number`. | 2,082 session-question pairs; 2,411 extra rows (max 5 answers to one question); 747 complete sittings have more rows than `total_questions` | Kept in staging and `int_responses_enriched` (`response_id` is unique). Deduplicated in `int_pupil_subject_daily` to one answer per (`session_id`, `question_id`): the **latest `answered_at`**, with `response_id` as tie-break. The latest answer is the pupil's final position, so it is the one scored. Every response is still counted in `n_responses`. |
| 2 | **Responses with no matching sitting** (`session_id` not in `assessment_sittings`) | 1,433 rows, 56 sessions, 44 pupils (Nov 2025 to Jun 2026) | Kept, and flagged `has_sitting = false` in `int_responses_enriched`. Relationship test at warn. Excluded from scores, since there is no assessment type, year group or completion status |
| 3 | **Sittings with no responses** | 79 (68 flagged `is_complete`): all 26 entrance exams, all 14 mocks and 39 summative sittings | Kept; they contribute nothing to % correct. See #14 for the entrance exams and mocks |
| 4 | **Responses timestamped after the sitting's `finished_at`** | 1,608 rows | Kept, since `answered_at` is the event time. Possibly late sync or re-answers (#1) |
| 5 | **`responses.session_type` is the constant `MOCK_TEST`.** Sittings use `summative_assessment` / `mock_session` / `entrance_exam` | All 63,707 rows | Kept as found in staging. `int_responses_enriched` takes `session_type` from the sitting, which is authoritative |
| 6 | **Implausible `year_group_at_sitting`**: years 11, 14 and 15, against a primary range of 1–6 (14 and 15 aren't UK year groups at all) | 25 sittings (10 / 5 / 10) | Kept as found; accepted-values test (1–13) at warn. Sittings outside 1–6 are excluded from KS2 scoring |
| 7 | **Null `started_at`** | 12 sittings | Not-null test at warn. Scoring doesn't need it: each response counts at its own `answered_at` |
| 8 | **Null `finished_at`** | 13 sittings, all `is_complete = false` | Expected for incomplete sittings |
| 9 | **Very long sittings** (median 15 min; p99 ~34 days, max ~47 days) | tail | A sitting is placed in time by its responses' `answered_at`, not its start or finish. Sets the 60-day `sitting_lookback_days` |
| 10 | **`seconds_taken` = 0 or null** | 3,156 zeros (≈ the 3,279 no-attempts); 25 nulls | Not used for scoring; left as is |
| 11 | **Fewer distinct questions than `total_questions` in complete sittings** | 49 complete sittings (9 have fewer rows than `total_questions`) | Scored on the questions actually answered. Unanswered questions have no `question_id`, so they can't be attributed to a subject and aren't counted |
| 12 | **Pupils with no activity** | 61 of 242 have no sittings and no responses; 17 more have sittings but no responses | Listed in `dim_pupils` (`has_sittings = false` for the 61). Every pupil still gets a row per scoreable subject in `fct_pupil_subject_sats_score` and the app table, with `has_evidence = false` and a null score: no score is imputed, because an invented number would be read as a measurement. Today 164 pupils have at least one score and 78 (these 61 + 17) have none |
| 13 | **Wellbeing and Screeners have no meaningful correct/incorrect values** | 93 + 181 questions in `course_hierarchy` | Not scored (see the subject mapping under Assumptions) |
| 14 | **Entrance-exam and mock sittings have no responses** (`profile_09_entrance_exams`). The 6 pupils who sat an entrance exam have no responses at all: none under other sessions and none among the orphans (#2). 25 of the 26 entrance-exam sittings are also recorded as Year 11, 14 or 15, so they are the out-of-range sittings in #6; only 1 is Year 6 | 26 entrance-exam sittings (2 assessments, 6 pupils, sat 2–3 Sep 2026); 14 mock sittings (7 assessments, 11 pupils, Aug–Sep 2026); 0 responses in either | Both types stay in the eligibility filter, so their answers count if they arrive. Today they add nothing: every SATs score comes from non-survey summative sittings alone. No pupil-subject depends on them (0 of 317 eligible pupil-subjects have entrance-exam evidence) |

## Assumptions

- **Staging is 1:1 with `de_raw`.** Explicit casts, no renames (the raw names are already clear), no joins and no filters. Soft-deleted rows (`is_deleted`) are kept in staging and filtered in `int_pupil_subject_daily`, so point-in-time logic can decide how to treat them.
- **Which sittings count towards SATs.** Sittings are `summative_assessment` (2,469; 103 assessments; mostly `fixed_question`, plus 125 `survey`), `mock_session` (14; `adaptive` / `non_adaptive`) and `entrance_exam` (26). Non-survey summative, mock and entrance-exam sittings count; surveys don't, because they aren't marked. In practice only the summative sittings contribute, because the mock and entrance-exam sittings have no responses (DQ #14).
- **Entrance exams stay in the filter but contribute nothing today.** In principle they are marked attainment tests and belong in the evidence. In this data they carry none: all 26 entrance-exam sittings have no responses, and the 6 pupils who sat them have no responses anywhere (DQ #14). 25 of the 26 are also recorded as Year 11, 14 or 15, so the year-group rule (1–6) would exclude them anyway. Including or excluding them changes no score. They stay eligible so that, if their answers are loaded later, a Year 6 entrance exam counts like any other marked test. The caveat would then apply: selective-school (11+) papers are usually harder than KS2, so a pupil's % correct on one may understate their SATs score. Re-run `profile_09_entrance_exams` before relying on them. Mock sittings are in the same position (14 sittings, no responses).
- **A pupil's current year group skips entrance exams.** `pupils` has no year group, so `dim_pupils.latest_year_group` is taken from the pupil's most recent sitting, skipping entrance exams and year groups outside 1–13. The entrance-exam sittings are the latest sitting for the 6 pupils who sat them and are mostly recorded as Year 11, 14 or 15 (DQ #6, #14), so including them would label those pupils as Year 11. It is a display attribute only: scoring filters on each sitting's own `year_group_at_sitting`.
- **"Every pupil, in every subject".** Every non-deleted pupil in `pupils` (all 242 today) × every *scoreable* subject (5 of the 7). Wellbeing and Screeners are excluded because they have no correct/incorrect values to score (DQ #13). A pupil-subject with no eligible evidence gets a row with a null score rather than an imputed one (DQ #12).
- **Subject → KS2 SATs paper mapping.** The brief asks for a score in *every* subject. Atom's subjects don't match the KS2 papers (Reading; Grammar, Punctuation and Spelling, GPS; Mathematics) one-to-one, so each scoreable Atom subject is mapped to the nearest KS2 paper as a **proxy**. That paper's GOV.UK raw-to-scaled table then converts the % correct.

  | Atom `subject_name` | KS2 paper used for scaling | Rationale |
  |---|---|---|
  | English | Reading | The hierarchy has no reading-vs-GPS split at subject level, so all English is treated as reading |
  | Verbal Reasoning | GPS | Closest language-mechanics skill set (vocabulary, word structure, spelling patterns) |
  | Maths | Mathematics | Direct match |
  | Science | Mathematics | KS2 science has no scaled-score test; Mathematics is the closest numerical/reasoning proxy |
  | Non-Verbal Reasoning | Mathematics | Pattern, sequence and spatial reasoning (shapes, rotations, number-like series) are closest to the problem-solving and geometry in the maths paper; nothing in NVR is language-based, so neither English paper fits |
  | Wellbeing | not scored | No meaningful correct/incorrect values (checked by aggregate query) |
  | Screeners | not scored | No meaningful correct/incorrect values (checked by aggregate query) |

  The mapping lives in the `atom_subject_ks2_paper` seed, so it is explicit and easy to change. Each score records which KS2 paper was used (`is_proxy_paper`), so a proxy score is never confused with a like-for-like one. Splitting English across Reading and GPS is under What I'd do next.
- **Retakes.** 10 pupil-assessment pairs were sat more than once (max 3). No pupil saw the same question twice across sittings, so retakes appear to draw different questions. Every sitting counts, and point-in-time scores use the answers up to `as_of`.
- **No-attempts** (`is_no_attempt`, 3,279 rows; never correct) count as answered and incorrect.
- **The scoring method rests on three further assumptions** (pupils are assessed at their own year group, one Atom question ≈ one KS2 mark, proxy papers are adequate), set out in [Step 1, section 6](docs/01-scoring-methodology.md#6-assumptions-this-rests-on).

## What I'd do next

**Pipeline robustness**

- **Guard the incremental window anchor.** Add a warn-level test that `answered_at` is not in the future (tests may use the current time, business logic may not). Or cap the anchor at the latest plausible day, so one bad timestamp can't freeze the window.
- **Keep `int_responses_enriched` in step with late data and dimension changes.** Schedule a periodic backfill over a wider range (for example the past 60 days, which covers the longest sitting), or reprocess the responses whose sitting, pupil or question changed. Partition `de_raw.responses` on `answered_at` so that incremental runs stop scanning the whole source.
- **Source ingestion timestamps.** `ingested_at` is the dbt run time, because `de_raw` has no load timestamp. If the raw tables carried one (for example from the loader), use it instead, so that system time reflects when Atom received the correction rather than when dbt next ran.
- **Clear emptied days in `int_pupil_subject_daily`.** Pass the window's day list as static `partitions` to `insert_overwrite`, so a day whose believed responses all disappear is emptied rather than keeping stale counts.
- **Snapshot `pupils`.** `pupils` has no timestamps, so `dim_pupils` is current state only, and a change to `is_deleted` can't be dated. A dbt snapshot (`check` strategy on `is_deleted`) would give the pupil dimension history, so "every pupil as of a date" could exclude pupils deleted by then.

**App and marts**

- **Stored score history.** `fct_pupil_subject_sats_score` is rebuilt for one `as_of_date`; past dates are recomputed by passing `sats_as_of_date`. If analysts or the app need history without rebuilding (for example "every pupil as it stood each month", or trend charts), make it incremental on `as_of_date`, one partition per snapshot date, and add a score-history app table.
- **`dim_questions`.** A question → subtopic → topic dimension for topic-level marts.
- **Expose the audit trail to the app.** Add a mart and app table of corrected marks (superseded `corrected` versions alongside the current value), so that the app can flag or explain a score that changed.

**Scoring method**

- **Test the year-group assumption.** Compare projected scores with real KS2 results for pupils who have since sat SATs, broken down by the year group the score was projected from. If projections from younger year groups are consistently too high or too low, adjust for it.
- **Latest-round score.** Add a score from each pupil's most recent assessment round (consecutive active days grouped together), as a sharper view of current attainment than a fixed 30-day window, which is mostly empty under termly assessment.
- **Split English into Reading vs GPS.** Investigate whether `topic_id` / `subtopic_id` in `course_hierarchy` identify reading-comprehension vs grammar/punctuation/spelling content (and likewise for Verbal Reasoning), and if so, replace the subject-level proxy mapping with a topic-level one.
- **Ask Atom about the missing entrance-exam and mock responses.** All 40 of these sittings exist but have no responses (DQ #14), which looks like an extract or pipeline gap rather than real behaviour. If the answers can be loaded, re-run `profile_09_entrance_exams` and decide whether 11+ papers need their own conversion rather than the KS2 table.

## AI usage

Built with Claude Code. Chat logs are in [`docs/ai-logs/`](docs/ai-logs/), one file per session. Claude only saw schemas, metadata and aggregates, never row-level pupil data. See `.claude/CLAUDE.md` (data governance) and `.claude/hooks/block_row_level_data.py`. `.claude/CLAUDE.md` contains further project context. Relevant skills provided by bigquery and dbt plugins installed as part of project set up.

My workflow was as follows:
- Discuss the task in a Claude chat. This was exploratory and interactive, in order to get a feel for the kinds of questions I should be thinking about;
- The outcome of that freeform conversation was a series of steps that outlined a broad plan;
- Each step of that plan was given to Claude Code in plan mode;
- Once a plan was finalised, it was executed, a PR was raised, I reviewed, and merged;
- Each plan and execution is contained in each of the Claude log files in the `docs` folder.
