# Step 2: Models and table design

This is the second task in the brief: build the tables between the raw data and the answer so they last. In practice that means four things:

| Requirement | Where it is covered |
|---|---|
| **Re-runnable:** two runs give the same result | [Re-runnability and incremental design](#re-runnability-and-incremental-design) |
| **Point-in-time:** a score can be recomputed as it stood on any date | [Audit trail](#audit-trail-versions-not-overwrites), and `fct_pupil_subject_sats_score` rebuilt for any `sats_as_of_date` ([Step 1, section 7](01-scoring-methodology.md#7-how-it-fits-the-table-design)) |
| **Scale:** `responses` grows past 100m rows | [Scaling to production volumes](#scaling-to-production-volumes) |
| **App-DB ready:** outputs move into the production database | `app_pupil_subject_sats_score` in [Models](#models): flat, explicit types, enforced contract, stable key |

"DQ #n" refers to the [Data quality issues](../README.md#data-quality-issues) table in the README.

## Layers

| Layer | Purpose |
|---|---|
| `staging/` | 1:1 cleaned views over `de_raw` |
| `intermediate/` | reusable joins and grain changes |
| `marts/` | wider analytics marts, reusable beyond SATs |
| `app/` | app-ready, contract-enforced tables for the production application DB |

### Lineage

```mermaid
flowchart LR
    subgraph src["de_raw (source, read-only)"]
        r[(responses)]
        s[(assessment_sittings)]
        p[(pupils)]
        c[(course_hierarchy)]
    end

    subgraph stg["staging (views, 1:1 with source)"]
        stg_r[stg_de_raw__responses]
        stg_s[stg_de_raw__assessment_sittings]
        stg_p[stg_de_raw__pupils]
        stg_c[stg_de_raw__course_hierarchy]
    end

    subgraph int["intermediate (incremental, partitioned by day)"]
        int_re["int_responses_enriched<br/>versioned responses"]
        int_d["int_pupil_subject_daily<br/>deduplicated daily counts"]
    end

    subgraph seeds["seeds (GOV.UK + mapping)"]
        sd_map[atom_subject_ks2_paper]
        sd_tests[ks2_scaled_score_tests]
        sd_conv[ks2_scaled_score_conversion]
    end

    subgraph marts["marts"]
        fct_a["fct_pupil_subject_sats_score<br/>every pupil × subject × window, as of a date"]
        dim_p[dim_pupils]
        dim_s[dim_subjects]
    end

    subgraph app["app (contract enforced)"]
        app_s["app_pupil_subject_sats_score<br/>current score, every pupil × subject"]
    end

    r --> stg_r
    s --> stg_s
    p --> stg_p
    c --> stg_c

    stg_r --> int_re
    stg_s --> int_re
    stg_c --> int_re
    stg_p --> int_re
    int_re --> int_d

    int_d --> fct_a
    dim_p --> fct_a
    dim_s --> fct_a
    sd_tests --> fct_a
    sd_conv --> fct_a

    stg_p --> dim_p
    stg_s --> dim_p
    stg_c --> dim_s
    sd_map --> dim_s

    fct_a --> app_s
```

Edges follow the `ref()`s in the SQL. The score path runs down the middle: responses are enriched and versioned, collapsed to daily counts per pupil and subject, then filtered to eligible answers, summed over trailing windows as of one date and converted with the GOV.UK tables in `fct_pupil_subject_sats_score`. That mart joins the sums onto a pupil × subject spine from the dimensions, so every pupil has a row, and the app table is its headline window. The dimensions are built from staging and seeds, not from responses, so they stay cheap to rebuild. Nothing in `app/` reads below `marts/`.

## Models

| Model | Layer | Grain | Materialisation | What it does |
|---|---|---|---|---|
| `int_responses_enriched` | intermediate | one row per **version** of a response (`response_version_id`); `not is_superseded` gives one row per `response_id` | incremental (`insert_overwrite`), partitioned daily on `answered_at`, clustered on `pupil_id`, `subject_id` | Left-joins every response to its sitting, course hierarchy and pupil. Keeps an audit trail: a corrected response is soft-deleted (`is_superseded`) and a new version is inserted, never overwritten (see "Audit trail" below). Enrichment only: it keeps repeat answers and responses with no sitting (`has_sitting = false`), and does not filter soft deletes. Those decisions are made in marts. The sitting's `session_type` replaces the responses' constant `MOCK_TEST`. |
| `int_pupil_subject_daily` | intermediate | one row per pupil × subject × `answered_date` × sitting context (`has_sitting`, `session_type`, `sitting_style`, `year_group_at_sitting`) | incremental (`insert_overwrite`), partitioned daily on `answered_date`, clustered on `pupil_id`, `subject_id` | Daily counts from the **believed** responses only: current versions (`not is_superseded`) whose sitting and pupil aren't soft-deleted. **Deduplicated** (DQ #1): `n_answered`, `n_attempted` (excludes no-attempts) and `n_correct` count only the latest answer per (`session_id`, `question_id`), on the day it was given; `n_responses` counts every believed response. The sitting context is kept in the grain so marts can apply eligibility rules. Rewrites `sitting_lookback_days` (default 60) days per run, so a late re-answer can demote an earlier one; holds no history, so `--full-refresh` is safe. |
| `atom_subject_ks2_paper` | seed | one row per Atom subject | seed | The subject → KS2 paper proxy mapping (see [Assumptions](../README.md#assumptions)). Wellbeing and Screeners have a null paper and are not scored. |
| `fct_pupil_subject_sats_score` | mart | one row per non-deleted pupil × scoreable subject × `score_window`, as of `as_of_date` | table | **The SATs score for every pupil, in every subject.** A spine of `dim_pupils` × `dim_subjects` (`is_scoreable`) × windows (`past_year`, the default; `past_6_months`; `past_3_months`). Eligible daily counts are summed exactly over each window ending `as_of_date`, left-joined on, and converted: pooled % correct → equivalent raw mark → 2026 GOV.UK scaled score, with `is_proxy_paper`, `is_below_test_standard` and `is_low_evidence` flags. No evidence gives `has_evidence = false` and a null score. `as_of_date` is the var `sats_as_of_date`, or the latest `answered_date` loaded. |
| `app_pupil_subject_sats_score` | app | one row per non-deleted pupil × scoreable subject (always) | table, contract enforced | **What the web app reads.** The headline-window (`past_year`) rows of `fct_pupil_subject_sats_score`: `as_of_date`, `has_evidence`, `scaled_score` (null when there is no evidence: "no score yet"), `last_evidence_date`, and the `is_below_test_standard`, `is_low_evidence` and `is_proxy_paper` display flags. Narrow and flat for the Postgres app DB (text / integer / date / boolean), keyed on a stable `pupil_subject_sats_score_id` for upserts. A singular test fails the build if any pupil × subject is missing. Method columns stay in the mart. |
| `dim_pupils` | mart | one row per `pupil_id` (every pupil, active or not) | table | The pupil side of the "every pupil" spine (DQ #12). Current state only: `has_sittings`, `n_sittings`, first and last sitting times, and `latest_year_group` (latest non-entrance-exam sitting with a year group of 1–13; DQ #6, #14). Summarised from sittings, not responses, so it stays cheap to rebuild. Not for point-in-time logic: use `year_group_at_sitting`. |
| `dim_subjects` | mart | one row per `subject_id` | table | Atom subjects from the course hierarchy, with `ks2_subject_code`, `is_proxy_paper` and `is_scoreable` from `atom_subject_ks2_paper`, plus question, topic and subtopic counts. A test fails the build if a new subject has no mapping. |

**Dimensions: why only these two.** `dim_pupils` and `dim_subjects` are the spine for "every pupil, in every subject": evidence exists only where pupils answered, so a row for every pupil × scoreable subject, including pupils with no evidence (DQ #12), has to come from the dimensions. `fct_pupil_subject_sats_score` crosses them (non-deleted pupils, scoreable subjects) and left-joins the evidence. `dim_subjects` also checks the subject mapping: a test fails the build if a new subject has no KS2 paper. Session type gets no dimension: it is a three-value code with no attributes of its own, so it stays on the facts. A `dim_questions` (topic and subtopic) would help topic-level marts beyond SATs, but nothing needs it yet (see [What I'd do next](../README.md#what-id-do-next)). The dims aren't copied into `app/`: the production DB has its own pupils table, so the app table denormalises the attributes it needs (`subject_name`, `is_proxy_paper`) onto each score row.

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
- **`fct_pupil_subject_sats_score`** is a table rebuilt in full each run. It is a pure function of `as_of_date`, the daily counts and the vars, and `as_of_date` comes from the data (or a var), never the clock, so reruns give the same rows. Verified: 3,630 rows (242 pupils × 5 subjects × 3 windows), and builds with and without `sats_as_of_date`.
- **Known limitation (daily counts):** `insert_overwrite` replaces only the days that have output rows. If every believed response on a day were later superseded or soft-deleted, that day would keep its old counts, and the scores would still count them. Across all pupils that is very unlikely. The fix is static `partitions` (the window's full day list), so empty days are cleared too.
- **Known risk:** a response with a far-future `answered_at`, such as a clock error, would move the window anchor (`max(answered_at)`) forward. Later runs would then stop reprocessing recent days. See [What I'd do next](../README.md#what-id-do-next).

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
- **Daily counts are the scaling step.** The score mart never touches responses: it reads `int_pupil_subject_daily`, at most one row per pupil × subject × day × sitting context, however many questions were answered, and only the longest window (365 days) of it, pruned on `answered_date` when `sats_as_of_date` is set. Its output is pupils × scoreable subjects × windows rows, bounded by the number of pupils, not by `responses`. The app table reads only its default-window rows.
- **Deduplication** ("latest answer per (`session_id`, `question_id`)") needs a sitting's full history, which is why `int_pupil_subject_daily` uses a 60-day `sitting_lookback_days` rather than the 3-day `responses_lookback_days`. Both reads prune on `int_responses_enriched`'s `answered_at` partitions.
