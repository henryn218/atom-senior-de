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

### Models

| Model | Layer | Grain | Materialisation | What it does |
|---|---|---|---|---|
| `int_responses_enriched` | intermediate | one row per **version** of a response (`response_version_id`); `not is_superseded` gives one row per `response_id` | incremental (`insert_overwrite`), partitioned daily on `answered_at`, clustered on `pupil_id`, `subject_id` | Left-joins every response to its sitting, course hierarchy and pupil. Keeps an audit trail: a corrected response is soft-deleted (`is_superseded`) and a new version is inserted, never overwritten (see "Audit trail" below). Enrichment only: it keeps repeat answers and responses with no sitting (`has_sitting = false`), and does not filter soft deletes. Those decisions are made in marts. The sitting's `session_type` replaces the responses' constant `MOCK_TEST`. |
| `int_pupil_subject_daily` | intermediate | one row per pupil × subject × `answered_date` × sitting context (`has_sitting`, `session_type`, `sitting_style`, `year_group_at_sitting`) | incremental (`insert_overwrite`), partitioned daily on `answered_date`, clustered on `pupil_id`, `subject_id` | Daily counts from the **believed** responses only: current versions (`not is_superseded`) whose sitting and pupil aren't soft-deleted. **Deduplicated** (DQ #1): `n_answered`, `n_attempted` (excludes no-attempts) and `n_correct` count only the latest answer per (`session_id`, `question_id`), on the day it was given; `n_responses` counts every believed response. The sitting context is kept in the grain so marts can apply eligibility rules. Rewrites `sitting_lookback_days` (default 60) days per run, so a late re-answer can demote an earlier one; holds no history, so `--full-refresh` is safe. |
| `atom_subject_ks2_paper` | seed | one row per Atom subject | seed | The subject → KS2 paper proxy mapping (see Assumptions). Wellbeing and Screeners have a null paper and are not scored. |
| `fct_pupil_subject_sats_score_daily` | mart | one row per pupil × subject × `score_date` × `score_window` | incremental (`insert_overwrite`), partitioned daily on `score_date`, clustered on `pupil_id`, `subject_id` | **The SATs score.** Running sums of the eligible daily counts over each trailing window (`past_year`, the default; `past_6_months`; `past_3_months`), on every day the pupil answered eligible questions in the subject. Pooled % correct → equivalent raw mark → 2026 GOV.UK scaled score, with `is_default_window`, `is_proxy_paper`, `is_below_test_standard` and `is_low_evidence` flags. |
| `app_pupil_subject_sats_score` | app | one row per pupil × subject | table, contract enforced | **What the web app reads.** The latest headline-window (`past_year`) score per pupil and subject from the fact: `scaled_score`, its `score_date`, and the `is_below_test_standard`, `is_low_evidence` and `is_proxy_paper` display flags. Narrow and flat for the Postgres app DB (text / integer / date / boolean), keyed on a stable `pupil_subject_sats_score_id` for upserts. No row means no eligible evidence yet. History and method columns stay in the fact. |
| `dim_pupils` | mart | one row per `pupil_id` (every pupil, active or not) | table | The pupil side of the "every pupil" spine (DQ #12). Current state only: `has_sittings`, `n_sittings`, first and last sitting times, and `latest_year_group` (latest non-entrance-exam sitting with a year group of 1–13; DQ #6, #14). Summarised from sittings, not responses, so it stays cheap to rebuild. Not for point-in-time logic: use `year_group_at_sitting`. |
| `dim_subjects` | mart | one row per `subject_id` | table | Atom subjects from the course hierarchy, with `ks2_subject_code`, `is_proxy_paper` and `is_scoreable` from `atom_subject_ks2_paper`, plus question, topic and subtopic counts. A test fails the build if a new subject has no mapping. |

**Dimensions: why only these two.** `dim_pupils` and `dim_subjects` exist because the app table needs a row for every pupil × scoreable subject, including pupils with no evidence, and the fact only has rows where there is evidence. Session type gets no dimension: it is a three-value code with no attributes of its own, so it stays on the facts. A `dim_questions` (topic and subtopic) would help topic-level marts beyond SATs, but nothing needs it yet (see What I'd do next). The dims aren't copied into `app/`: the production DB has its own pupils table, so the app table denormalises the attributes it needs (`subject_name`, `ks2_subject_code`, `is_proxy_paper`) onto each score row.

## SATs scaling method

### Step 1: methodology

> **Status: built** in `fct_pupil_subject_sats_score_daily` (see 7).

**In short:** for each pupil and Atom subject, take the % of eligible questions answered correctly in each trailing window up to the `as_of` date: past year (the default), past 6 months and past 3 months. Map the subject to its proxy KS2 paper (see Assumptions). Turn the % into an equivalent raw mark on that paper (`round(% × max_raw_score)`), then look the mark up in the GOV.UK conversion table for one fixed reference year.

The score is a **projection**: "if this pupil sat the current KS2 paper and performed as they do on Atom, this is the scaled score they would get". It is not a measured SATs result.

#### 1. Eligible responses

Starting from `responses`, a response counts towards the score only if:

| Rule | Why |
|---|---|
| Deduplicated to one answer per (`session_id`, `question_id`): the latest `answered_at`, with `response_id` as tie-break (DQ #1) | A re-answered question should count once, not up to 5 times |
| It belongs to a known sitting (DQ #2) | Orphan responses have no assessment type or year group |
| The sitting is `summative_assessment` (not `survey` style), `mock_session` or `entrance_exam` | These are all marked attainment tests. Surveys aren't marked. Today only summative sittings contribute: every mock and entrance-exam sitting has no responses (DQ #14). Those two types stay in the filter so their answers count if they arrive. See Assumptions |
| `year_group_at_sitting` is between 1 and 6 (DQ #6) | Outside the primary range, so not KS2 evidence |
| The question's subject maps to a KS2 paper (Wellbeing and Screeners don't; DQ #13) | No meaningful correct/incorrect values |
| `answered_at` ≤ `as_of`, and `answered_at` > `as_of` − `window_days` | Point-in-time, plus recency (see 3) |

No-attempts count as answered and incorrect. Unanswered questions in a sitting (DQ #11) are **not** counted: they have no `question_id`, so they can't be attributed to a subject. This refines the earlier proposal, which counted them as incorrect in complete sittings.

Incomplete sittings still count, for the questions actually answered. Abandoning a test half-way says nothing about the questions not reached.

#### 2. Subject → KS2 paper

Use the proxy mapping under Assumptions, held in a small seed (`atom_subject_ks2_paper`): English → reading, Verbal Reasoning → GPS, and Maths, Science and Non-Verbal Reasoning → maths. Each output row carries `ks2_subject_code` and an `is_proxy_paper` flag, so Science-as-maths is never read as a like-for-like score.

#### 3. % correct: pooled over trailing windows (past 3 months, 6 months, year)

```
pct_correct = n_correct / n_answered    -- over eligible responses in (as_of − window_days, as_of]
```

Each pupil-subject gets **one score per window**, held in a `score_window` column:

| `score_window` | `window_days` | `is_default_window` |
|---|---|---|
| `past_year` | 365 | true |
| `past_6_months` | 182 | false |
| `past_3_months` | 91 | false |

- **Pooled, not averaged.** The % is computed over all questions in the window together, rather than as an average of per-sitting % or per-sitting scaled scores. A 5-question quiz then weighs less than a 40-question mock. Averaging scaled scores would also be wrong, because the conversion tables aren't linear.
- **Several windows rather than all time or a single window.** A SATs score should reflect current attainment, so a Year 6 pupil shouldn't be held back by their Year 3 answers. Different users want different trade-offs between recency and coverage, though. All windows are sums over the same daily counts (see 7), so each extra window costs one more row per pupil-subject, not a new pipeline. The window list is a dbt var (`sats_score_windows`).
- **`past_year` is the default** (`is_default_window = true`): the headline score when only one is shown. It is the only window that scored every active pupil-subject in every month of the data, and it pools about three assessment rounds, so one bad day moves it least.
- **Event time.** Each response counts at its own `answered_at`, not at the sitting's start or finish. Sittings can run for weeks (DQ #9), and `started_at` is sometimes null (DQ #7).

**Why these windows: evidence from `profile_08_score_window_coverage`** (aggregate-only, run 2026-12-07). The data runs from 2025-11-10 to 2026-09-16, about 10 months. Pupils are assessed in **termly rounds**:

- Half of the gaps between a pupil-subject's active days are 1–2 days (the same round spread over consecutive days).
- Most of the rest are 80–96 days: the next term's round. The longest decile is up to 158 days, across the summer.

At month-end `as_of` dates, this is the share of pupil-subjects active in the past year that each window can score:

| Window | Coverage across months | Comment |
|---|---|---|
| 30 days | 0–84%; **0%** in Dec, Apr and Aug; usually under 20% | Mostly empty between rounds, so **dropped** |
| 91 days | 10–100%; falls to 10–16% in Aug–Sep | A round is about 91 days apart, so the score blinks off just before the next round and over the summer |
| 182 days | 79–100% | Always spans at least one round, except just after the summer |
| 365 days | **100%** every month | Spans every round; currently equal to all-time, as the data covers under a year |

When a window has any evidence, it almost always has 20 or more questions: a median of about 55 per round, per subject. So the low-evidence flag (see 5) rarely fires. The real limit is whether the window holds a round at all.

**30 days was considered and dropped.** With termly assessments, a 30-day score is null for most pupils in most months, and when it isn't, it equals the latest round. If a "latest round" view is wanted, it is better modelled explicitly, as the score from the pupil's most recent assessment round (see What I'd do next). It can also be re-added by appending 30 to `sats_score_windows`.

#### 4. % → equivalent raw mark → scaled score

```
equivalent_raw_mark = round(pct_correct × max_raw_score)        -- max from ks2_scaled_score_tests
scaled_score        = conversion[reference_year, ks2_subject_code, equivalent_raw_mark]
```

- **Use the GOV.UK table rather than a straight line.** The tables compress around 100 and stretch at the ends (see below). Looking up the equivalent raw mark keeps that shape.
- **Round to the nearest whole mark** (BigQuery `round`, halves away from zero, which is deterministic). Interpolating between marks would add little: the coarsest paper, reading, has 50 marks, so each mark is 2 percentage points and moves the score by at most about 1–2 scaled points.
- **One fixed reference year: 2026** (dbt var `ks2_reference_year`). The tables re-equate each year to hold the standard constant, so the latest one is the best statement of the current standard. A pupil's own SATs year often hasn't happened yet, so there is no table to match it to. Pinning the year keeps re-runs deterministic: adding a 2027 seed changes nothing until the var is bumped. Every row records `conversion_table_year`. *Alternative considered:* averaging the 2024–2026 scaled scores at each raw mark, to smooth out one paper's quirks. Rejected for now as less transparent. It would make a cheap sensitivity check.
- **Edge cases:**
  - Equivalent marks 0–2 have no scaled score in the table (working below the test standard). These are reported as **80**, the floor of the range the brief asks for, with `is_below_test_standard = true`, so the floor isn't mistaken for a measured 80.
  - Top marks already cap at 120 in the tables.

*Worked example (2026 tables):* 44 of 55 eligible maths questions correct is 80%, which is 0.80 × 110 = 88 marks, which converts to 108. 18 of 25 English questions correct is 72%, which is 36 of 50 reading marks, which converts to 108. A pupil who gets exactly half right scores 100 in reading and GPS but 99 in maths (55 of 110 marks; 100 needs 56).

#### 5. Coverage and confidence

"Every pupil, in every subject" includes pupils with no evidence (DQ #12). The output therefore has one row per pupil × scoreable subject, built from `dim_pupils` crossed with `dim_subjects` (`where is_scoreable`) rather than from the responses:

| Situation | `scaled_score` | Flags |
|---|---|---|
| ≥ 20 eligible questions in the window | from the table | none |
| 1–19 eligible questions | from the table | `is_low_evidence = true` |
| No eligible questions in the window | null | `has_evidence = false` |

The threshold of 20 is a judgement and is set by a dbt var. Below about 20 questions, one question moves the % by 5 points or more, which is several scaled points. `n_answered` and `n_correct` are output alongside the score, so consumers can apply their own threshold. A pupil with no evidence gets a null rather than an imputed score: inventing 100 for an inactive pupil would be worse than saying "unknown".

#### 6. Assumptions this rests on

1. **Atom assessments are pitched at the pupil's own year group.** The GOV.UK tables are calibrated for Year 6 pupils sitting Year 6 papers. Many pupils here are younger, and answer questions written for their year. The method assumes that how well a pupil does on work set for their year shows how well they will do on the Year 6 paper at the end of Year 6. For example, a Year 4 pupil who gets 80% of Year 4 maths right is given the score a Year 6 pupil would get for 80% of the KS2 maths paper. So a Year 4 pupil's score means "on track for X at the end of Year 6", not "would score X if they sat the paper today" (they would score much lower, having not yet been taught most of it). This is the largest assumption. If Atom's questions aren't matched to year group (say, Year 4 questions are easier for a Year 4 pupil than the KS2 paper is for a Year 6 pupil), scores for younger pupils will come out too high. Checking it needs data we don't have, such as Atom pupils' actual SATs results (see What I'd do next).
2. **Atom % correct is comparable to KS2 % of marks.** KS2 questions carry 1–3 marks, whereas Atom questions are right or wrong. Each Atom question is treated as one mark.
3. **The proxy papers are adequate** for subjects that have no KS2 test of their own (Science, Verbal Reasoning, Non-Verbal Reasoning).

#### 7. How it fits the table design

```
int_responses_enriched ──► int_pupil_subject_daily ──► fct_pupil_subject_sats_score_daily
 (versioned responses)      (deduplicated daily counts)   (running-window scores)
                                                            ▲   ▲
                     atom_subject_ks2_paper, ks2_scaled_score_tests/_conversion (seeds)
```

- **Daily counts:** `int_pupil_subject_daily` deduplicates repeat answers (rule 1) and counts `n_answered` / `n_correct` per pupil × subject × day, keeping the sitting context in the grain so the eligibility rules can be applied downstream.
- **Scores:** `fct_pupil_subject_sats_score_daily` applies the eligibility rules and the subject → paper seed, then for each window in `sats_score_windows` takes `sum(...) over (partition by pupil_id, subject_id order by unix_date(answered_date) range between window_days − 1 preceding and current row)`. A window of N days on `score_date` D covers answers on D − N + 1 to D: the README's `(as_of − window_days, as_of]` at daily grain. Each window is a separate `union all` block because a RANGE frame needs a literal offset. Rows exist on each **pupil-subject active day** (a day with eligible answers in that subject), the days on which that score can rise or fall because of new evidence. Every row therefore has evidence, so there is no `has_evidence` column.
- **Window flag:** `score_window` names the window, `window_days` and `window_start_date` give its span, and `is_default_window` marks the headline (`past_year`). A singular test checks there is exactly one default per pupil-subject-day.
- **Point-in-time:** each row is the score as it stood at the end of `score_date`. For an `as_of` that isn't an active day, recompute the sum from `int_pupil_subject_daily` over `(as_of − window_days, as_of]`: the score is a pure function of (`as_of`, the believed responses up to `as_of`, the vars). Carrying forward the latest earlier row is only right if no answers have dropped out of the window since.
- **App table (next):** the latest score per pupil × every scoreable subject, including pupils with no evidence (null score, `has_evidence = false`; DQ #12): `dim_pupils` × `dim_subjects`, left-joined to this fact. See What I'd do next.

### Reference data: KS2 conversion tables

Each July the Standards and Testing Agency (STA) publishes a table for each KS2 test that converts a pupil's total raw mark into a scaled score from 80 to 120. A score of 100 or more means the pupil met the expected standard. The 2024, 2025 and 2026 tables are seeded as `ks2_scaled_score_conversion`, with one row per (year, subject, raw mark). The test metadata is seeded as `ks2_scaled_score_tests`. Both are generated by `scripts/fetch_ks2_scaled_scores.py`, which fetches the GOV.UK pages, validates them (marks 0..max with no gaps, scores within 80–120, scores never falling as marks rise), and writes the CSVs deterministically.

What the tables show, and why it matters for the mapping:

- **Only three subjects have scaled scores:** grammar, punctuation and spelling (GPS, 70 marks), reading (50 marks) and maths (110 marks). Writing is teacher-assessed and science is only sampled, so neither has a scaled score.
- **The tables change every year.** STA re-equates them so that a given scaled score means the same standard whatever the paper's difficulty. The raw mark needed for 100 moved like this:

  | Test | Max marks | 2024 | 2025 | 2026 |
  |---|---|---|---|---|
  | GPS | 70 | 35 (50%) | 35 (50%) | 34 (49%) |
  | Reading | 50 | 27 (54%) | 28 (56%) | 25 (50%) |
  | Maths | 110 | 54 (49%) | 58 (53%) | 56 (51%) |

- **The tables are not linear.** The scores compress near 100 and stretch at the ends. For example, maths in 2025 needs 4 extra marks per scaled point around 100, but 1 mark per point near the top. A straight line from 0–100% onto 80–120 would therefore be wrong.
- **The lowest marks get no scaled score.** In every year, 0–2 marks get no scaled score: the pupil is reported as working below the test standard. These rows are kept, with a null `scaled_score`.
- **Top marks cap at 120.** For example, maths in 2025 scores 120 for both 109 and 110 marks.

### Reference data sources

All published by the Standards and Testing Agency on GOV.UK, Crown copyright, [Open Government Licence v3.0](https://www.nationalarchives.gov.uk/doc/open-government-licence/version/3/). Retrieved 7 December 2026.

- [Key stage 2 tests: 2024 scaled scores (conversion tables)](https://www.gov.uk/government/publications/key-stage-2-tests-2024-scaled-scores/2024-key-stage-2-scaled-score-conversion-tables)
- [Key stage 2 tests: 2025 scaled scores (conversion tables)](https://www.gov.uk/government/publications/key-stage-2-tests-2025-scaled-scores/2025-key-stage-2-scaled-score-conversion-tables)
- [Key stage 2 tests: 2026 scaled scores (conversion tables)](https://www.gov.uk/government/publications/key-stage-2-tests-2026-scaled-scores/2026-key-stage-2-scaled-score-conversion-tables)

## Point-in-time and idempotency

### Audit trail: versions, not overwrites

`int_responses_enriched` never overwrites a response. If a response's values change in the source, for example a mark that was ingested as incorrect and later corrected to correct:

- The version already stored is **soft-deleted**: `is_superseded = true`, `superseded_at` = when the correction was ingested, `superseded_reason = 'corrected'`.
- A **new version** is inserted with the corrected values, `is_superseded = false` and its own `ingested_at`.
- A response that disappears from the source is soft-deleted with `superseded_reason = 'removed_from_source'`, not dropped.

A version changes when any enriched value changes (`record_hash` over every column), so a corrected sitting, pupil or question also creates new versions of its responses.

| Column | Meaning |
|---|---|
| `response_version_id` | Primary key: one version of one response (`response_id` + `ingested_at`) |
| `record_hash` | Fingerprint of every enriched value; a new version is written when it changes |
| `ingested_at` | When this version was written: the dbt run's start time (`run_started_at`), shared by every row the run wrote |
| `is_superseded` | Soft-delete flag; false for the current version |
| `superseded_at` / `superseded_reason` | When and why it was soft-deleted (`corrected` or `removed_from_source`); null if current |

This gives the table **two time axes**. `answered_at` is event time: when the pupil answered. `ingested_at` / `superseded_at` is system time: when the warehouse believed it.

- **Current state** (what marts use): `where not is_superseded`.
- **What the app could have shown at time T:** `where ingested_at <= T and (superseded_at is null or superseded_at > T)`.
- **Marks that were later corrected:** `superseded_reason = 'corrected'` rows, joined on `response_id` to the current version. This shows a mark the app displayed that later changed.

`ingested_at` is system metadata, not business logic, so it doesn't break determinism. It is only stamped on new versions; rows carried forward keep their original value.

### Re-runnability and incremental design

- **How a run works.** Each run reads a window of days from staging, and the same days from the table itself. It then rewrites those daily partitions (`insert_overwrite`) with three sets of rows:
  - every stored row that isn't affected: past versions, and current versions whose values are unchanged;
  - the current versions that changed or vanished, now soft-deleted;
  - new versions.
  Rows are carried forward rather than replaced, so no history is lost. A day never becomes empty, because removed responses stay as soft-deleted rows.
- **Idempotent.** With unchanged staging, a run writes exactly the rows already stored, with the same `ingested_at`. Verified: a normal run and a backfill over the full date range both left the table at 63,707 rows, with every test passing.
- **Deterministic window.** The window starts `responses_lookback_days` (dbt var, default 3) days before the latest loaded day, truncated to midnight. It is anchored to the table's own latest `answered_at`, not to `current_timestamp()`. `insert_overwrite` replaces whole daily partitions, so a mid-day cutoff would drop the start of that day.
- **Event time is preserved.** `answered_at` and the sitting start and finish are carried through untouched, so marts can rebuild any `as_of` date.
- **Changes outside the window wait for a backfill.** Staging changes to days older than the window aren't picked up by a normal run. That covers late responses, corrected history, and changes to sittings, pupils or the hierarchy. Run a backfill (below) for those days.
- **Full refresh is blocked.** A `--full-refresh` would rebuild from staging and discard every superseded version, so the model sets `full_refresh: false` and dbt ignores the flag. To rebuild deliberately, accepting the loss of history (for example after a schema change, since `on_schema_change` is `fail`), pass both: `dbt build -s int_responses_enriched --full-refresh --vars '{allow_audit_full_refresh: true}'`.
- **`int_pupil_subject_daily`** rewrites `sitting_lookback_days` (default 60) days before its own latest `answered_date`, longer than the longest sitting (47 days, DQ #9), because a new answer can make an answer given earlier in the same sitting no longer the latest. It reads responses from a further 60 days back so every sitting touching a rewritten day is ranked on its full history. Verified: a rerun and a full-range backfill both left it at 1,596 rows, with the reconciliation test passing (`n_responses` = believed responses; `n_answered` = distinct believed (`session_id`, `question_id`)).
- **`fct_pupil_subject_sats_score_daily`** is a pure function of the daily counts and the vars. A change to day d's counts moves every score from d to d + 364 (the longest window), so:
  - a normal run rewrites from `sitting_lookback_days` before its own latest `score_date`, matching the daily model's rewrite;
  - a backfill of `[start, end]` rewrites `[start − 60, end + 60 + 364]`;
  - both read daily counts from a further 364 days back, so every running sum sees its whole window.
  Verified: a rerun, a full-range backfill and a `--full-refresh` all left it at 3,927 rows (1,309 pupil-subject-days × 3 windows), with every test passing.
- **Known limitation (daily counts and scores):** `insert_overwrite` replaces only the days that have output rows. If every believed response on a day were later superseded or soft-deleted, that day would keep its old counts, and the fact would keep that day's old scores. Across all pupils that is very unlikely. The fix is static `partitions` (the window's full day list), so empty days are cleared too.
- **Known risk:** a response with a far-future `answered_at`, such as a clock error, would move the window anchor (`max(answered_at)`) forward. Later runs would then stop reprocessing recent days. See "What I'd do next".

### Backfilling corrected history

When rows for a past period are corrected in the source, reprocess exactly those days, and rebuild everything downstream (`+`) for them:

```bash
uv run dbt build -s int_responses_enriched+ \
  --vars '{backfill_start_date: "2026-03-01", backfill_end_date: "2026-03-31"}'
```

- Both dates are inclusive UTC days. The macro `get_backfill_window` turns them into a date range, and stops the run at compile time if only one is set, a date doesn't parse, or the end is before the start.
- The backfill compares staging with the stored current versions for those days, in the same way as a normal run. Changed responses get a new version and their old one is soft-deleted. Removed responses are soft-deleted. Unchanged responses are left exactly as they are. A backfill is therefore safe to repeat, and the audit trail records what it corrected.
- Responses whose `answered_at` was itself corrected must have both the old and the new day inside the range. If the old day is outside, its version isn't superseded, and the `unique` test on current `response_id`s fails.
- If the correction is to a dimension (a sitting, pupil or question), backfill the days whose responses it touches. If the affected period is unknown, backfill the full date range: this is the history-preserving equivalent of a full refresh.

## Scaling to production volumes

- **`int_responses_enriched`** is partitioned by day on `answered_at`, so marts that filter on an answer-date range read only those partitions. It is clustered on `pupil_id`, `subject_id`, the keys the scoring marts group and filter by. Incremental runs read only the lookback window of responses. The three dimension tables are small (at most about 10k rows) and are read in full.
- **Versioning cost.** Each run reads the window's partitions from the table as well as from staging, and compares one `record_hash` per response. Corrections are rare, so the table grows by roughly one row per correction, not per run. Consumers filter `not is_superseded`. If superseded rows ever became a large share of the table, add `is_superseded` as a third cluster key.
- **Limitation: the source isn't partitioned.** `de_raw.responses` has no partitioning or clustering (checked with `bq show`), so even an incremental run scans the source in full. At production scale it should be partitioned on `answered_at`, and then the window filter would prune it too.
- **Daily counts are the scaling step.** The scoring fact never touches responses: it reads `int_pupil_subject_daily`, at most one row per pupil × subject × day × sitting context, however many questions were answered. An incremental run reads about 60 + 364 days of those daily rows (partition-pruned on `answered_date`) and rewrites about 60 days of scores. Its output grows with pupil-subject active days × 3 windows, not with `responses`.
- **Deduplication** ("latest answer per (`session_id`, `question_id`)") needs a sitting's full history, which is why `int_pupil_subject_daily` uses a 60-day `sitting_lookback_days` rather than the 3-day `responses_lookback_days`. Both reads prune on `int_responses_enriched`'s `answered_at` partitions.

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

## Step 3: Predicting GCSE results

GCSEs come five years after KS2, so any prediction from primary-school work is a long-range one. The plan is to start with something simple that can be explained and checked, then add complexity only where the data shows it makes predictions more accurate.

### Baseline: a linear mapping from SATs score to GCSE grade

The SATs scores built in this project are the natural starting point. KS2 attainment is the strongest single predictor of GCSE attainment, and it is what the DfE itself uses as the prior-attainment baseline for Progress 8. The baseline is a straight-line mapping per subject pair, `predicted_grade = a + b × scaled_score` (for example KS2 maths → GCSE maths, KS2 reading → GCSE English Language), rounded and capped to the 9–1 range. Before Atom has outcome data, `a` and `b` can be set from published national figures that link KS2 scores to GCSE grades. Once outcome data exists, they are fitted from it.

The baseline matters even if it is later replaced: every more complex model has to beat it, by a margin worth the extra complexity, to justify its place. It also inherits the uncertainty of Step 1. A Year 3 pupil's SATs score is itself a projection, so a GCSE prediction made from it is a projection of a projection, and should be shown with a wide range, not a single grade.

### Training data: historical SATs and GCSE results

A better model needs pupils whose outcomes we already know: their **actual KS2 results**, their **actual GCSE results** five years later, and the Atom activity that came before. Without that, there is nothing to fit a model to or to measure its accuracy against. Points to note:

- **Where it comes from.** Atom doesn't hold GCSE results, and most pupils leave Atom long before Year 11. Options are collecting results from parents or schools with consent, a data-sharing agreement with partner schools, or an application to the DfE's National Pupil Database (which has its own approval process and restrictions).
- **Time lag.** A pupil in Year 6 today sits GCSEs in five years, so the training set is always built from older cohorts. Changes to the KS2 tests, to GCSE grading (such as the move from A*–G to 9–1) and to grade distributions (2020–21 teacher-assessed grades) must be handled, or those cohorts left out.
- **Selection bias.** Atom families are not a random sample of pupils (many are preparing for selective-school entrance), and those who report GCSE results may differ again from those who don't. The model needs checking for how well it holds up on pupils unlike the training set.
- **Point-in-time features.** The point-in-time design in this project means training features can be rebuilt as they stood on a given date (for example, the end of Year 6), so the model is not trained on information it wouldn't have had when the prediction was made.

### Further features, and the data protection questions they raise

Several data points would probably make predictions more accurate, but each raises data protection questions, and some are special category data under UK GDPR:

| Data point | Why it might help | Data protection concern |
|---|---|---|
| Ethnicity | Attainment gaps between groups are well documented | Special category data under UK GDPR: needs an Article 9 condition, and risks a model that bakes in and repeats existing gaps |
| Gender | Known differences by subject (e.g. English) | Personal data; risk of reinforcing stereotypes in what a pupil is told they can achieve |
| Location / address | A proxy for deprivation (e.g. IMD, IDACI) and local school quality | Identifying, especially combined with other fields; postcode is a proxy for ethnicity and income |
| School type (comprehensive, grammar, independent) | Secondary school strongly shapes GCSE outcomes | Lower risk on its own, but a pupil's grammar or independent school place is itself an outcome partly driven by family wealth |
| Sibling results | Shared home environment | Data about a different person, who has not consented and may not be an Atom user |

Whether Atom can use any of these depends on the lawful basis, the consent families gave, the purpose they were told about, the fact that the data subjects are children (the ICO Children's Code applies), and whether the result is fair to every group. These are not decisions an engineer should make alone. **I would consult a data governance or data protection specialist** (likely leading to a DPIA) before collecting or using any of them, and agree in writing which fields are in scope. A model built only from attainment data (Atom work and SATs) is a reasonable first version while that is worked out.

### Choice of model

I would consult a data science or ML specialist on which models to try and how to evaluate them. For tabular data like this, these tend to work well and are good candidates:

- **Linear and ordinal regression.** An extension of the baseline with more features. Easy to explain to schools and parents, and a strong benchmark.
- **Random forests.** Pick up interactions and non-linear effects (for example, a high maths score mattering more for some subjects than others) with little tuning.
- **Gradient-boosted trees** (e.g. XGBoost, LightGBM). Usually the most accurate on tabular data, at the cost of being harder to explain.

Whatever the model, it should be judged on held-out cohorts (train on older years, test on the most recent), report a range or probability per grade rather than a single grade, and be checked for accuracy separately across groups of pupils, not just overall.

### Use existing published work where it is good enough

Government bodies already publish work linking KS2 to GCSE outcomes: the DfE's Attainment 8 estimates by KS2 prior attainment (used for Progress 8) and KS2–KS4 transition matrices, built on the full national cohort rather than Atom's subset. Before building anything, it is worth checking whether these predictions are accurate enough for Atom's purpose, by testing them against whatever outcome data Atom can gather. If they are, using them (with the source cited, like the KS2 conversion tables in `seeds/`) is cheaper, easier to defend, and avoids most of the data protection questions above. Atom's own model is only worth building if it is clearly more accurate, for example because Atom's year-on-year activity data tells us more than a single KS2 score does.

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
