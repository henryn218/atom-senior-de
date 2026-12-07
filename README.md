# Atom Learning: pupil SATs scores (Data Engineer take-home)

## Overview

_TODO_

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

## Architecture and lineage

| Layer | Purpose |
|---|---|
| `staging/` | 1:1 cleaned views over `de_raw` |
| `intermediate/` | reusable joins and grain changes |
| `marts/` | wider analytics marts, reusable beyond SATs |
| `app/` | app-ready, contract-enforced tables for the production application DB |

_TODO: lineage diagram_

## SATs scaling method

_TODO_

## Point-in-time and idempotency

_TODO_

## Scaling to production volumes

_TODO_

## Data quality issues

Profiled with the aggregate-only queries in [`analyses/`](analyses/) (`profile_01`–`profile_07`), run against `de_raw` on 2026-12-07. To re-run one, compile it with `dbt compile -s <name>`, then run `bq query --use_legacy_sql=false --location=europe-west2 < target/compiled/atom_sats/analyses/<name>.sql`. The handling column is a **proposal**, to be confirmed when the staging models are built.

**Clean.** No exact duplicate rows. Primary keys are unique and non-null: `response_id`, `session_id`, `pupil_id`, and `question_id` in `course_hierarchy`, which has one row per question with exactly one atom → subtopic → topic → subject. Subject labels have no variants: 7 subjects, each with a 1:1 `subject_id`↔`subject_name`. Every response points to a known pupil and question, and every sitting points to a known pupil. No rows are soft-deleted (`is_deleted` is false everywhere). No response has `is_correct` and `is_no_attempt` both true. No nulls apart from those listed below.

| # | Issue | Size | Proposed handling |
|---|---|---|---|
| 1 | **Same question answered more than once in a sitting.** Each repeat has its own `response_id` and the same `question_number`. | 2,082 session-question pairs; 2,411 extra rows (max 5 answers to one question); 747 complete sittings have more rows than `total_questions` | Dedupe in staging to one answer per (`session_id`, `question_id`), keeping the **latest `answered_at`** with `response_id` as tie-break. Open question: first or last answer? |
| 2 | **Responses with no matching sitting** (`session_id` not in `assessment_sittings`) | 1,433 rows | Keep in staging; flag `has_sitting`. Exclude from sitting-based scores, since there is no assessment, year group or completion status |
| 3 | **Sittings with no responses** | 79 (68 flagged `is_complete`) | Keep in the sittings model; they contribute nothing to % correct |
| 4 | **Responses timestamped after the sitting's `finished_at`** | 1,608 rows | Keep, since `answered_at` is the event time. Possibly late sync or re-answers; check overlap with #1 |
| 5 | **`responses.session_type` is the constant `MOCK_TEST`.** Sittings use `summative_assessment` / `mock_session` / `entrance_exam` | All 63,707 rows | Drop from responses; take `session_type` from the sitting |
| 6 | **Implausible `year_group_at_sitting`**: years 11, 14 and 15, against a primary range of 1–6 | 25 sittings (10 / 5 / 10) | Keep as found; flag out-of-range (outside 1–6) and exclude from KS2 scoring |
| 7 | **Null `started_at`** | 12 sittings | Fall back to `min(answered_at)` for point-in-time ordering |
| 8 | **Null `finished_at`** | 13 sittings, all `is_complete = false` | Expected for incomplete sittings |
| 9 | **Very long sittings** (median 15 min; p99 ~34 days, max ~47 days) | tail | Treat a sitting as "as of" its responses' `answered_at`, not its start or finish |
| 10 | **`seconds_taken` = 0 or null** | 3,156 zeros (≈ the 3,279 no-attempts); 25 nulls | Not used for scoring; leave as is |
| 11 | **Fewer distinct questions than `total_questions` in complete sittings** | 49 complete sittings (9 have fewer rows than `total_questions`) | Score on questions actually answered; unanswered ones count as incorrect only if the sitting is complete (see Assumptions) |
| 12 | **Pupils with no activity** | 61 of 242 have no sittings and no responses; 17 more have sittings but no responses | Still listed in the pupil dimension, with a null SATs score and a flag, so that "every pupil" is visibly covered |

## Assumptions

Open questions from profiling, to be settled in the staging and marts work:

- **Which sittings count towards SATs.** Sittings are `summative_assessment` (2,469; 103 assessments; mostly `fixed_question`, plus 125 `survey`), `mock_session` (14; `adaptive` / `non_adaptive`) and `entrance_exam` (26). Proposal: use non-survey summative and mock sittings, and exclude surveys and entrance exams.
- **Which subjects count.** The hierarchy covers English, Maths, Science, Verbal Reasoning, Non-Verbal Reasoning, Screeners and Wellbeing. KS2 SATs cover English (reading, GPS) and Maths. Proposal: score English and Maths only, and keep the other subjects in the wider marts.
- **Retakes.** 10 pupil-assessment pairs were sat more than once (max 3). No pupil saw the same question twice across sittings, so retakes appear to draw different questions. Proposal: every sitting counts, and point-in-time scores use the sittings up to `as_of`.
- **No-attempts** (`is_no_attempt`, 3,279 rows; never correct) count as incorrect.

## Step 3: Predicting GCSE results

_TODO_

## What I'd do next

_TODO_

## AI usage

Built with Claude Code. Chat logs are in `docs/ai-logs/`. Claude only saw schemas, metadata and aggregates, never row-level pupil data. See `.claude/CLAUDE.md` (data governance) and `.claude/hooks/block_row_level_data.py`.
