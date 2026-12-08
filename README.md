# Atom Learning: pupil SATs scores (Data Engineer take-home)

## Overview

This project gives every pupil a projected KS2 SATs score (80–120) in every Atom subject, built from their answers to Atom assessments. It is a dbt project on BigQuery that reads the four raw tables in `de_raw` (responses, sittings, pupils, course hierarchy) and writes to a personal dataset.

**How a score is made.** For each pupil and subject, take the share of eligible questions answered correctly over a trailing window (past year by default; past 6 and 3 months as well). Map the subject to the nearest KS2 paper (reading, GPS or maths). Turn the % into an equivalent raw mark on that paper, and look it up in the 2026 GOV.UK raw-to-scaled conversion table. The score is a projection, "what this pupil would score on the KS2 paper if they did as well as they do on Atom", not a measured result. Flags mark scores below the test standard, scores built on fewer than 20 questions, and subjects scored on a proxy paper (Science, Verbal and Non-Verbal Reasoning).

**What is built.**

- **Staging** views, 1:1 with the raw tables.
- **Intermediate** incremental models: every response enriched with its sitting, subject and pupil, kept as an audit trail of versions rather than overwritten. These are then collapsed to deduplicated daily counts per pupil and subject.
- **Marts:** `fct_pupil_subject_sats_score_daily` holds every pupil's score in each window on every day it changed, so a score can be traced back through time. `dim_pupils` and `dim_subjects` sit alongside it.
- **App:** `app_pupil_subject_sats_score` is a narrow, contract-enforced table of each pupil's latest headline score per subject, ready to move into the production database.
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

Profiled with the aggregate-only queries in [`analyses/`](analyses/) (`profile_01`–`profile_09`), run against `de_raw` on 2026-12-07. To re-run one, compile it with `dbt compile -s <name>`, then run `bq query --use_legacy_sql=false --location=europe-west2 < target/compiled/atom_sats/analyses/<name>.sql`. The handling column is a **proposal**, to be confirmed when the staging models are built.
Found while profiling the raw tables (aggregate queries only) and while building staging. Tests marked "warn" flag the issue without failing the build.

| # | Issue | Size | Decision |
|---|---|---|---|
| 1 | `responses.session_type` is always `MOCK_TEST`, but `assessment_sittings.session_type` is `summative_assessment` / `entrance_exam` / `mock_session`. | all 63,707 responses | Treat `assessment_sittings.session_type` as authoritative. Both are kept as found in staging. |
| 2 | `(session_id, question_id)` is not unique in `responses`: some questions were answered more than once in the same session. | 63,707 rows, 61,296 distinct pairs | Not deduped in staging (`response_id` is unique). Decide downstream which attempt counts. |
| 3 | Responses whose `session_id` has no row in `assessment_sittings`. | 1,433 responses, 56 sessions, 44 pupils (Nov 2025 to Jun 2026) | Kept in staging; relationship test at warn. Downstream models that need sitting metadata will drop them. |
| 4 | `year_group_at_sitting` includes 14 and 15, which aren't UK year groups (valid range 1 to 13). | 15 sittings | Accepted-values test at warn. Year 11 (10 sittings) is valid but unexpected for primary data. |
| 5 | `assessment_sittings.started_at` is null. | 12 sittings | Not-null test at warn. |
| 6 | Only 181 of 242 pupils have any sitting. | 61 pupils | Not an error; those pupils will have no score. |

## Assumptions

- Staging is 1:1 with `de_raw`: explicit casts, no renames (the raw names are already clear), no joins and no filters. Soft-deleted rows (`is_deleted`) are kept in staging and filtered downstream, so point-in-time logic can decide how to treat them.
Profiled with the aggregate-only queries in [`analyses/`](analyses/) (`profile_01`–`profile_07`), run against `de_raw` on 2026-12-07. To re-run one, compile it with `dbt compile -s <name>`, then run `bq query --use_legacy_sql=false --location=europe-west2 < target/compiled/atom_sats/analyses/<name>.sql`. The handling column is a **proposal**, to be confirmed when the staging models are built.

**Clean.** No exact duplicate rows. Primary keys are unique and non-null: `response_id`, `session_id`, `pupil_id`, and `question_id` in `course_hierarchy`, which has one row per question with exactly one atom → subtopic → topic → subject. Subject labels have no variants: 7 subjects, each with a 1:1 `subject_id`↔`subject_name`. Every response points to a known pupil and question, and every sitting points to a known pupil. No rows are soft-deleted (`is_deleted` is false everywhere). No response has `is_correct` and `is_no_attempt` both true. No nulls apart from those listed below.

| # | Issue | Size | Proposed handling |
|---|---|---|---|
| 1 | **Same question answered more than once in a sitting.** Each repeat has its own `response_id` and the same `question_number`. | 2,082 session-question pairs; 2,411 extra rows (max 5 answers to one question); 747 complete sittings have more rows than `total_questions` | **Done:** deduplicated in `int_pupil_subject_daily` to one answer per (`session_id`, `question_id`), the **latest `answered_at`** with `response_id` as tie-break. The latest answer is the pupil's final position, so it is the one scored. Every response is still counted in `n_responses`. |
| 2 | **Responses with no matching sitting** (`session_id` not in `assessment_sittings`) | 1,433 rows | Keep in staging; flag `has_sitting`. Exclude from sitting-based scores, since there is no assessment, year group or completion status |
| 3 | **Sittings with no responses** | 79 (68 flagged `is_complete`): all 26 entrance exams, all 14 mocks and 39 summative sittings | Keep in the sittings model; they contribute nothing to % correct. See #14 for the entrance exams and mocks |
| 4 | **Responses timestamped after the sitting's `finished_at`** | 1,608 rows | Keep, since `answered_at` is the event time. Possibly late sync or re-answers; check overlap with #1 |
| 5 | **`responses.session_type` is the constant `MOCK_TEST`.** Sittings use `summative_assessment` / `mock_session` / `entrance_exam` | All 63,707 rows | Drop from responses; take `session_type` from the sitting |
| 6 | **Implausible `year_group_at_sitting`**: years 11, 14 and 15, against a primary range of 1–6 | 25 sittings (10 / 5 / 10) | Keep as found; flag out-of-range (outside 1–6) and exclude from KS2 scoring |
| 7 | **Null `started_at`** | 12 sittings | Fall back to `min(answered_at)` for point-in-time ordering |
| 8 | **Null `finished_at`** | 13 sittings, all `is_complete = false` | Expected for incomplete sittings |
| 9 | **Very long sittings** (median 15 min; p99 ~34 days, max ~47 days) | tail | Treat a sitting as "as of" its responses' `answered_at`, not its start or finish |
| 10 | **`seconds_taken` = 0 or null** | 3,156 zeros (≈ the 3,279 no-attempts); 25 nulls | Not used for scoring; leave as is |
| 11 | **Fewer distinct questions than `total_questions` in complete sittings** | 49 complete sittings (9 have fewer rows than `total_questions`) | Score on questions actually answered; unanswered ones count as incorrect only if the sitting is complete (see Assumptions) |
| 12 | **Pupils with no activity** | 61 of 242 have no sittings and no responses; 17 more have sittings but no responses | Listed in `dim_pupils` with `has_sittings = false` (61 pupils). The app table will give them a null SATs score and `has_evidence = false`, so "every pupil" is visibly covered |
| 13 | **Wellbeing and Screeners have no meaningful correct/incorrect values** | 93 + 181 questions in `course_hierarchy` | Excluded from SATs scoring (see the subject mapping under Assumptions) |
| 14 | **Entrance-exam and mock sittings have no responses** (`profile_09_entrance_exams`). The 6 pupils who sat an entrance exam have no responses at all: none under other sessions and none among the orphans (#2, which run Nov 2025–Jun 2026). 25 of the 26 entrance-exam sittings are also recorded as Year 11, 14 or 15, so they are the out-of-range sittings in #6; only 1 is Year 6 | 26 entrance-exam sittings (2 assessments, 6 pupils, sat 2–3 Sep 2026); 14 mock sittings (7 assessments, 11 pupils, Aug–Sep 2026); 0 responses in either | Keep both types in the eligibility filter, so their answers count if they arrive. Today they add nothing: every SATs score comes from non-survey summative sittings alone. No pupil-subject depends on them (0 of 317 eligible pupil-subjects have entrance-exam evidence) |

## Assumptions

Open questions from profiling, to be settled in the staging and marts work:

- **Which sittings count towards SATs.** Sittings are `summative_assessment` (2,469; 103 assessments; mostly `fixed_question`, plus 125 `survey`), `mock_session` (14; `adaptive` / `non_adaptive`) and `entrance_exam` (26). Decided: use non-survey summative, mock and entrance-exam sittings, and exclude surveys. In practice only the summative sittings contribute, because the mock and entrance-exam sittings have no responses (DQ #14).
- **Entrance exams stay in the filter but contribute nothing today (checked).** In principle they are marked attainment tests and belong in the evidence. In this data they carry none. All 26 entrance-exam sittings have no responses, and the 6 pupils who sat them have no responses anywhere (DQ #14). 25 of the 26 are also recorded as Year 11, 14 or 15, so the year-group rule (1–6) would exclude them anyway. No pupil-subject relies on them, so including or excluding them changes no score. They stay eligible so that, if their answers are loaded later, a Year 6 entrance exam counts like any other marked test. The caveat would then apply: selective-school (11+) papers are usually harder than KS2, so a pupil's % correct on one may understate their SATs score. Re-run `profile_09_entrance_exams` before relying on them. No `n_answered_entrance_exam` column is planned: it would always be 0. Mock sittings are in the same position (14 sittings, no responses).
- **A pupil's current year group skips entrance exams (decided).** `pupils` has no year group, so `dim_pupils.latest_year_group` is taken from the pupil's most recent sitting. Entrance exams are skipped, as are year groups outside 1–13. 25 of the 26 entrance-exam sittings are recorded as Year 11, 14 or 15, and they are the latest sitting for the 6 pupils who sat them (DQ #6, #14), so including them would label those pupils as Year 11. It is a display attribute only. Scoring filters on each sitting's own `year_group_at_sitting`.
- **Subject → KS2 SATs paper mapping (decided).** The brief asks for a score in *every* subject. Atom's subjects don't match the KS2 papers (Reading; Grammar, Punctuation and Spelling, GPS; Mathematics) one-to-one, so each scoreable Atom subject is mapped to the nearest KS2 paper as a **proxy**. That paper's GOV.UK raw-to-scaled table then converts the % correct.

  | Atom `subject_name` | KS2 paper used for scaling | Rationale |
  |---|---|---|
  | English | Reading | The hierarchy has no reading-vs-GPS split at subject level, so all English is treated as reading |
  | Verbal Reasoning | GPS | Closest language-mechanics skill set (vocabulary, word structure, spelling patterns) |
  | Maths | Mathematics | Direct match |
  | Science | Mathematics | KS2 science has no scaled-score test; Mathematics is the closest numerical/reasoning proxy |
  | Wellbeing | not scored | No meaningful correct/incorrect values (checked by aggregate query) |
  | Screeners | not scored | No meaningful correct/incorrect values (checked by aggregate query) |
  | Non-Verbal Reasoning | Mathematics | Pattern, sequence and spatial reasoning (shapes, rotations, number-like series) are closest to the problem-solving and geometry in the maths paper; nothing in NVR is language-based, so neither English paper fits |

  The mapping lives in a seed, so it is explicit and easy to change. Each pupil gets one scaled score per Atom subject, and the score records which KS2 paper was used for scaling, so a proxy score is never confused with a like-for-like one.
  **Follow-up:** check whether any `topic_id` / `subtopic_id` in `course_hierarchy` can tell Reading apart from GPS content within English (and Verbal Reasoning). If so, English could be split across the two papers instead of being treated wholesale as Reading. See "What I'd do next".
- **Retakes.** 10 pupil-assessment pairs were sat more than once (max 3). No pupil saw the same question twice across sittings, so retakes appear to draw different questions. Proposal: every sitting counts, and point-in-time scores use the sittings up to `as_of`.
- **No-attempts** (`is_no_attempt`, 3,279 rows; never correct) count as incorrect.

## What I'd do next

- **Guard the incremental window anchor.** Add a warn-level test that `answered_at` is not in the future (tests may use the current time, business logic may not). Or cap the anchor at the latest plausible day, so one bad timestamp can't freeze the window.
- **Keep `int_responses_enriched` in step with late data and dimension changes.** Schedule a periodic backfill over a wider range (for example the past 60 days, which covers the longest sitting), or reprocess the responses whose sitting, pupil or question changed. Partition `de_raw.responses` on `answered_at` so that incremental runs stop scanning the whole source.
- **Source ingestion timestamps.** `ingested_at` is the dbt run time, because `de_raw` has no load timestamp. If the raw tables carried one (for example from the loader), use it instead, so that system time reflects when Atom received the correction rather than when dbt next ran.
- **Clear emptied days in `int_pupil_subject_daily` and the score fact.** Pass the window's day list as static `partitions` to `insert_overwrite`, so a day whose believed responses all disappear is emptied rather than keeping stale counts and scores.
- **Widen the app table where the app needs it.** `app_pupil_subject_sats_score` has rows only where there is evidence, and shows a pupil's last score however old. Next: cross a pupil dimension with the scored subjects so pupils with no evidence get an explicit row (`has_evidence = false`, DQ #12); recompute or null headline scores whose window has aged out instead of carrying them forward; and add a score-history app table (pupil × subject × `score_date`) if the app draws trends.
- **App table of latest scores.** `app_pupil_subject_sats_score`: one row per pupil × scoreable subject × window, from `dim_pupils` crossed with `dim_subjects` (`where is_scoreable`) and left-joined to the latest `fct_pupil_subject_sats_score_daily` row, with an enforced contract. Pupils with no evidence get a null score and `has_evidence = false` (DQ #12), and windows whose evidence has aged out are recomputed or nulled rather than carried forward.
- **Snapshot `pupils`.** `pupils` has no timestamps, so `dim_pupils` is current state only, and a change to `is_deleted` can't be dated. A dbt snapshot (`check` strategy on `is_deleted`) would give the pupil dimension history, so "every pupil as of a date" could exclude pupils deleted by then.
- **`dim_questions`, and the fact reading `dim_subjects`.** A question → subtopic → topic dimension for topic-level marts. Separately, `fct_pupil_subject_sats_score_daily` could read `dim_subjects` rather than the seed directly, so the mapping is applied in one place.
- **Expose the audit trail to the app.** Add a mart and app table of corrected marks (superseded `corrected` versions alongside the current value), so that the app can flag or explain a score that changed.

- **Test the year-group assumption.** Compare projected scores with real KS2 results for pupils who have since sat SATs, broken down by the year group the score was projected from. If projections from younger year groups are consistently too high or too low, adjust for it.
- **Latest-round score.** Add a score from each pupil's most recent assessment round (consecutive active days grouped together), as a sharper view of current attainment than a fixed 30-day window, which is mostly empty under termly assessment.
- **Ask Atom about the missing entrance-exam and mock responses.** All 40 of these sittings exist but have no responses (DQ #14), which looks like an extract or pipeline gap rather than real behaviour. If the answers can be loaded, re-run `profile_09_entrance_exams` and decide whether 11+ papers need their own conversion rather than the KS2 table.
- **Split English into Reading vs GPS.** Investigate whether `topic_id` / `subtopic_id` in `course_hierarchy` identify reading-comprehension vs grammar/punctuation/spelling content, and if so, replace the subject-level proxy mapping with a topic-level one.

## AI usage

Built with Claude Code. Chat logs are in `docs/ai-logs/`. Claude only saw schemas, metadata and aggregates, never row-level pupil data. See `.claude/CLAUDE.md` (data governance) and `.claude/hooks/block_row_level_data.py`.
