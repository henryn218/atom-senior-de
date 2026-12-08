# Step 1: SATs score methodology

This is the first task in the brief: map a pupil's % correct on Atom assessments onto the KS2 scaled-score range (80–120), using the GOV.UK raw-to-scaled conversion tables. "DQ #n" refers to the [Data quality issues](../README.md#data-quality-issues) table in the README. The tables that implement it are described in [Step 2](02-models.md).


> **Status: built** in `fct_pupil_subject_sats_score` (every pupil × scoreable subject × window, as of a date). See section 7.

**In short:** for each pupil and Atom subject, take the % of eligible questions answered correctly in each trailing window up to the `as_of` date: past year (the default), past 6 months and past 3 months. Map the subject to its proxy KS2 paper (see [Assumptions](../README.md#assumptions)). Turn the % into an equivalent raw mark on that paper (`round(% × max_raw_score)`), then look the mark up in the GOV.UK conversion table for one fixed reference year.

The score is a **projection**: "if this pupil sat the current KS2 paper and performed as they do on Atom, this is the scaled score they would get". It is not a measured SATs result.

## 1. Eligible responses

Starting from `responses`, a response counts towards the score only if:

| Rule | Why |
|---|---|
| Deduplicated to one answer per (`session_id`, `question_id`): the latest `answered_at`, with `response_id` as tie-break (DQ #1) | A re-answered question should count once, not up to 5 times |
| It belongs to a known sitting (DQ #2) | Orphan responses have no assessment type or year group |
| The sitting is `summative_assessment` (not `survey` style), `mock_session` or `entrance_exam` | These are all marked attainment tests. Surveys aren't marked. Today only summative sittings contribute: every mock and entrance-exam sitting has no responses (DQ #14). Those two types stay in the filter so their answers count if they arrive. See [Assumptions](../README.md#assumptions) |
| `year_group_at_sitting` is between 1 and 6 (DQ #6) | Outside the primary range, so not KS2 evidence |
| The question's subject maps to a KS2 paper (Wellbeing and Screeners don't; DQ #13) | No meaningful correct/incorrect values |
| `answered_at` ≤ `as_of`, and `answered_at` > `as_of` − `window_days` | Point-in-time, plus recency (see 3) |

No-attempts count as answered and incorrect. Unanswered questions in a sitting (DQ #11) are **not** counted: they have no `question_id`, so they can't be attributed to a subject. This refines the earlier proposal, which counted them as incorrect in complete sittings.

Incomplete sittings still count, for the questions actually answered. Abandoning a test half-way says nothing about the questions not reached.

## 2. Subject → KS2 paper

Use the proxy mapping under [Assumptions](../README.md#assumptions), held in a small seed (`atom_subject_ks2_paper`): English → reading, Verbal Reasoning → GPS, and Maths, Science and Non-Verbal Reasoning → maths. Each output row carries `ks2_subject_code` and an `is_proxy_paper` flag, so Science-as-maths is never read as a like-for-like score.

## 3. % correct: pooled over trailing windows (past 3 months, 6 months, year)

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

**30 days was considered and dropped.** With termly assessments, a 30-day score is null for most pupils in most months, and when it isn't, it equals the latest round. If a "latest round" view is wanted, it is better modelled explicitly, as the score from the pupil's most recent assessment round (see [What I'd do next](../README.md#what-id-do-next)). It can also be re-added by appending 30 to `sats_score_windows`.

## 4. % → equivalent raw mark → scaled score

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

## 5. Coverage and confidence

How much a score can be trusted depends on how many eligible questions are behind it:

| Situation | `scaled_score` | Flags |
|---|---|---|
| ≥ 20 eligible questions in the window | from the table | none |
| 1–19 eligible questions | from the table | `is_low_evidence = true` |
| No eligible questions in the window | null | `has_evidence = false`, `is_low_evidence = true` |

The threshold of 20 is a judgement and is set by a dbt var. Below about 20 questions, one question moves the % by 5 points or more, which is several scaled points. `n_answered` and `n_correct` are output alongside the score, so consumers can apply their own threshold. A pupil with no evidence gets no score rather than an imputed one: inventing 100 for an inactive pupil would be worse than saying "unknown".

"Every pupil, in every subject" includes pupils with no evidence (DQ #12), so **every pupil × scoreable subject has a row**. `fct_pupil_subject_sats_score` and the app table are built from a spine of every non-deleted pupil in `dim_pupils` × every subject in `dim_subjects` with `is_scoreable`. The evidence is left-joined onto that spine, so a pupil-subject with none keeps its row with `has_evidence = false` and a null score. A singular test (`assert_sats_score_covers_every_pupil_subject`) fails the build if any pair is missing or duplicated. Today that is 242 pupils × 5 subjects = 1,210 app rows, of which 317 have a score; the 78 pupils with none are the 61 with no activity and the 17 whose sittings have no responses. "Every subject" means every subject that can be scored: Wellbeing and Screeners have no correct/incorrect values (DQ #13), so an 80–120 score for them would mean nothing.

## 6. Assumptions this rests on

1. **Atom assessments are pitched at the pupil's own year group.** The GOV.UK tables are calibrated for Year 6 pupils sitting Year 6 papers. Many pupils here are younger, and answer questions written for their year. The method assumes that how well a pupil does on work set for their year shows how well they will do on the Year 6 paper at the end of Year 6. For example, a Year 4 pupil who gets 80% of Year 4 maths right is given the score a Year 6 pupil would get for 80% of the KS2 maths paper. So a Year 4 pupil's score means "on track for X at the end of Year 6", not "would score X if they sat the paper today" (they would score much lower, having not yet been taught most of it). This is the largest assumption. If Atom's questions aren't matched to year group (say, Year 4 questions are easier for a Year 4 pupil than the KS2 paper is for a Year 6 pupil), scores for younger pupils will come out too high. Checking it needs data we don't have, such as Atom pupils' actual SATs results (see [What I'd do next](../README.md#what-id-do-next)).
2. **Atom % correct is comparable to KS2 % of marks.** KS2 questions carry 1–3 marks, whereas Atom questions are right or wrong. Each Atom question is treated as one mark.
3. **The proxy papers are adequate** for subjects that have no KS2 test of their own (Science, Verbal Reasoning, Non-Verbal Reasoning).

## 7. How it fits the table design

```
int_responses_enriched ──► int_pupil_subject_daily ──► fct_pupil_subject_sats_score ──► app_pupil_subject_sats_score
 (versioned responses)      (deduplicated daily counts)   (every pupil × subject × window,   (headline window,
                                                            as of one date)                   one row per pupil × subject)
                    dim_pupils × dim_subjects × windows (spine) ──┘ ▲
                              ks2_scaled_score_tests/_conversion (seeds)
```

- **Daily counts:** `int_pupil_subject_daily` deduplicates repeat answers (rule 1) and counts `n_answered` / `n_correct` per pupil × subject × day, keeping the sitting context in the grain so the eligibility rules can be applied downstream.
- **Scores:** `fct_pupil_subject_sats_score` applies the eligibility rules (section 1) to the daily counts, sums them over `(as_of − window_days, as_of]` for each window in `sats_score_windows`, and converts the pooled % with the GOV.UK tables. The sums are exact for `as_of_date`, so evidence that has aged out of a window drops out rather than being carried forward. The sums are left-joined onto a spine of every non-deleted pupil × scoreable subject × window (section 5), so every pupil has a row; the subject → paper mapping comes from `dim_subjects`.
- **Window flag:** `score_window` names the window, `window_days` and `window_start_date` give its span, and `is_default_window` marks the headline (`past_year`). The coverage test's "exactly one app row per pupil × subject" also guarantees exactly one default window.
- **Point-in-time:** the score is a pure function of (`as_of`, the believed responses up to `as_of`, the vars). To see scores as they stood on any date, rebuild with that date: `dbt build -s fct_pupil_subject_sats_score+ --vars '{sats_as_of_date: "2026-06-30"}'`. Without the var, `as_of_date` is the latest `answered_date` loaded in `int_pupil_subject_daily`, never the wall clock, so reruns give the same rows. Event timestamps and response versions are kept upstream, so any past date can be recomputed.
- **App table:** `app_pupil_subject_sats_score` is the `past_year` rows of `fct_pupil_subject_sats_score`: one row per pupil × scoreable subject, with a null score and `has_evidence = false` where there is no evidence (see [Step 2](02-models.md)).

## Reference data: KS2 conversion tables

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

## Reference data sources

All published by the Standards and Testing Agency on GOV.UK, Crown copyright, [Open Government Licence v3.0](https://www.nationalarchives.gov.uk/doc/open-government-licence/version/3/). Retrieved 7 December 2026.

- [Key stage 2 tests: 2024 scaled scores (conversion tables)](https://www.gov.uk/government/publications/key-stage-2-tests-2024-scaled-scores/2024-key-stage-2-scaled-score-conversion-tables)
- [Key stage 2 tests: 2025 scaled scores (conversion tables)](https://www.gov.uk/government/publications/key-stage-2-tests-2025-scaled-scores/2025-key-stage-2-scaled-score-conversion-tables)
- [Key stage 2 tests: 2026 scaled scores (conversion tables)](https://www.gov.uk/government/publications/key-stage-2-tests-2026-scaled-scores/2026-key-stage-2-scaled-score-conversion-tables)
