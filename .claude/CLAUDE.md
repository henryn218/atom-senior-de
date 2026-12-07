# Atom Learning: Data Engineer take-home (SATs scores)

## ⚠️ Data governance: read first

It is **not confirmed that Atom is comfortable with pupil data passing through Claude**. Until that is confirmed:

- **Work only with schemas, metadata and aggregates. Never with row-level data.**
- Allowed: `bq ls`, `bq show` (schema, row counts, partitioning), `bq query --dry_run`, `dbt parse|compile|build|run|test|ls`, and the MCP metadata tools (`list_*`, `get_table_info`, `get_dataset_info`, dbt lineage/node details).
- Profiling queries must return **aggregates only**: `count(*)`, `count(distinct …)`, `countif(… is null)`, `min`/`max` of dates and numerics, `approx_quantiles`, value-frequency counts on **low-cardinality categorical** columns (e.g. subject, year group). Never select IDs, names, or free text unless they are aggregated away. No `select *`, no `limit n` previews.
- Every `bq query` (other than `--dry_run`) needs the user's approval. Show the SQL and say why it is aggregate-only.
- **Denied** (in `.claude/settings.json` and by the hook `.claude/hooks/block_row_level_data.py`): `bq head|extract|cp`, `dbt show`, MCP `execute_sql`/`forecast`/`ask_data_insights`/preview tools, dbt-mcp `show`/`execute_sql`/`text_to_sql`, unused data-agent-kit servers (notebook, viz, spark, alloydb, bigtable, cloudsql, gcs, spanner), and reading `*.parquet|*.jsonl|*.avro`, CSVs outside `seeds/`, and `exports/`.
- dbt tests run with `store_failures: false`, so failing rows stay in BigQuery and only counts are printed.
- Permission rules match on prefixes and are not a hard guarantee. Follow the intent: if a command might print pupil rows, don't run it. Ask the user instead.
- Plugin telemetry is off (`DO_NOT_TRACK=1`).

## ⚠️ Git workflow: worktrees, branches, PRs

**Never work on, commit to, or push to `main`.** All changes reach `main` only through a reviewed pull request.

- **Start every session in its own git worktree on a new branch**, before editing anything. Use the `EnterWorktree` tool, or:
  `git worktree add ../atom-senior-de-<branch> -b <type>/<short-desc> main`
  Branch names: `feat/…`, `fix/…`, `docs/…`, `chore/…` (e.g. `feat/staging-models`). One branch per logical piece of work.
- In a new worktree, run `uv sync` and `uv run dbt deps`, and copy `.env` from the main checkout (it is git-ignored).
- Commit in small, logical steps with clear messages that explain why. Commit `uv.lock`/`package-lock.yml` changes. Never commit `.env`, `target/`, or data exports.
- When the work is done, push the branch and open a PR to `main` (`gh pr create --base main`). The PR description covers: what changed, why, assumptions/decisions, how it was verified (`dbt build` result, test counts), and follow-ups.
- **Do not merge PRs.** The user reviews and merges. After a merge, clean up with `git worktree remove` and delete the branch.
- Keep the branch current by rebasing on `main` (`git fetch && git rebase origin/main`). Never force-push to `main`. Force-pushing your own feature branch is fine with `--force-with-lease`.
- Enforced by `.claude/hooks/protect_main.py`: commits, merges, rebases and resets are blocked while on `main`, as are any push to `main` and `gh pr merge`.

## The brief (summary)

Source: `~/Downloads/take-home-task-data-engineer.pdf`. Time budget: **~2 hours**. If something can't be done in that time, write it under "What I'd do next" in the README.

**Produce a SATs score (80–120 scaled score) for every pupil, in every subject.**

1. **Score mapping:** map a pupil's % correct on Atom assessments onto the KS2 scaled-score range, using GOV.UK raw-to-scaled conversion tables and other external data. These are public reference data and belong in `seeds/`.
2. **Robust table design**, built to last:
   - **Re-runnable:** two runs give the same result (deterministic, no `current_timestamp()` in business logic, idempotent incrementals).
   - **Point-in-time:** a pupil's score can be recomputed as it stood on any date (keep event timestamps; scores derivable for an `as_of` date; history rather than overwrite).
   - **Scale:** `responses` will grow by more than 100m rows. Partition on event date, cluster on pupil/subject keys, use incremental models with a lookback window, and never full-scan in the app layer.
   - **App-DB ready:** output tables migrate into the production application database.
3. **Write-up:** explain how GCSE results could be predicted from primary-school work: data, assumptions, why. A few paragraphs in the README.

Reviewers assess **Structure** (what sits between raw and answer), **Judgement** (ambiguous brief, so state the decisions made), and **Clarity** (SQL and docs someone else can pick up). Simple and well reasoned beats clever. No ML or statistics needed.

## Data

- Source: `atom-analytics-candidates.de_raw` (read-only), declared in `models/staging/de_raw/_de_raw__sources.yml`.
  - `responses`: one row per question answered (correct/incorrect)
  - `assessment_sittings`: one row per assessment sat
  - `pupils`: one row per pupil
  - `course_hierarchy`: one row per question → subtopic → topic → subject
- Target: `atom-analytics-candidates.henry_naish` (env var `DBT_BQ_DATASET`; location **europe-west2**, same as `de_raw`). All models go into this one dataset; `macros/generate_schema_name.sql` ignores custom schemas.
- Interpret tables as found (see source schemas below).

### Source schemas (from `bq show`, metadata only)

Row counts are as of 2026-12-07. No source is partitioned or clustered, and every column is NULLABLE, so nothing is enforced at source. These are the presumed grains. Profiling queries in `analyses/profile_*.sql` check them, and the findings live in the README's Data quality section.

| Table | Rows | Presumed grain | Columns (type) |
|---|---|---|---|
| `responses` | ~63.7k | one row per `response_id` (a question answered in a sitting) | `response_id`, `pupil_id`, `session_id`, `session_type`, `question_id` (STRING); `is_correct`, `is_no_attempt` (BOOL); `seconds_taken`, `question_number` (INT64); `answered_at` (TIMESTAMP) |
| `assessment_sittings` | ~2.5k | one row per `session_id` | `session_id`, `pupil_id`, `assessment_id`, `session_type`, `style` (STRING); `year_group_at_sitting`, `total_questions` (INT64); `is_complete`, `is_deleted` (BOOL); `started_at`, `finished_at` (TIMESTAMP) |
| `pupils` | 242 | one row per `pupil_id` | `pupil_id` (STRING); `is_deleted` (BOOL). No year group or school here: year group comes from `assessment_sittings.year_group_at_sitting` |
| `course_hierarchy` | ~10.6k | one row per `question_id` (to be verified: `atom_id` may fan it out) | `question_id`, `atom_id`, `subtopic_id`, `topic_id`, `subject_id`, `subject_name` (STRING) |

Join keys: `responses.session_id` → `assessment_sittings.session_id`; `pupil_id` (responses and sittings) → `pupils`; `responses.question_id` → `course_hierarchy.question_id`. `pupil_id` and `session_type` are denormalised onto `responses` and can disagree with the sitting.

- **Write down every ambiguity and data quality issue, and the decision taken**, in the README's Assumptions and Data quality sections.

## Model layers

| Layer | Folder | Prefix | Materialisation | Responsibility |
|---|---|---|---|---|
| Staging | `models/staging/de_raw/` | `stg_de_raw__` | view | 1:1 with source. Rename, cast, dedupe, light cleaning. No joins. |
| Intermediate | `models/intermediate/` | `int_` | view / ephemeral / incremental | Reusable joins and grain changes, e.g. responses enriched with subject. |
| Marts | `models/marts/` | `fct_` / `dim_` | table / incremental | **Wider analytics marts**, reusable beyond SATs (e.g. pupil-subject performance over time). |
| App | `models/app/` | `app_` | table, **enforced contracts** | **App-ready outputs** for the production DB. Built **only from marts**. Flat, explicit types, stable primary keys, no nested/repeated fields, documented columns. |
| Seeds | `seeds/` | | seed | Public reference data only (GOV.UK scaled-score lookups). |

Conventions:
- One YAML file per folder (`_<folder>__models.yml`). Every model gets a description, a primary-key `unique` + `not_null` test, and relationship tests where relevant.
- SQL style: lowercase, CTEs (`import` CTEs, then logical CTEs, then `final`), trailing commas, explicit column lists in marts and app (no `select *`). Lint with sqlfluff.
- Use `dbt_utils.generate_surrogate_key` for composite keys. Put deterministic `qualify row_number()` tie-breakers on stable columns.
- Large models: `partition_by` on a date column, `cluster_by` on the common filter keys, `incremental_strategy='insert_overwrite'` or `merge` with a documented lookback.

## Commands

```bash
set -a; source .env; set +a              # DBT_BQ_DATASET etc. (copy from .env.example)
uv sync                                    # install dbt-core, dbt-bigquery, sqlfluff
uv run dbt deps
uv run dbt debug
uv run dbt build                           # run + test everything
uv run dbt build -s +app_<model>           # one model and its parents
uv run sqlfluff lint models/
export PATH="$HOME/google-cloud-sdk/bin:$PATH"   # gcloud/bq are not on PATH by default
gcloud auth application-default login            # dbt auth (oauth via ADC)
```

## Tooling

- dbt Core 1.12 + dbt-bigquery (pinned in `pyproject.toml`, managed by uv).
- Claude plugins (project scope): `bigquery-data-analytics` (Google BigQuery MCP; metadata tools only), `data-agent-kit` (GCP data-engineering skills; most MCP servers denied), `dbt@dbt-agent-marketplace` (dbt Labs skills).
- `.mcp.json`: local `dbt-mcp` (CLI and dev lineage only; remote/SQL/show tools disabled).

## Deliverables checklist

- [ ] SQL models (staging → intermediate → marts → app) + tests + docs
- [ ] Seeded GOV.UK scaled-score lookup with source cited
- [ ] README: what was built, how the pieces fit, data quality issues, assumptions, point-in-time and idempotency design, scaling, GCSE prediction write-up, next steps
- [ ] Models materialised in the personal BigQuery dataset (`uv run dbt build`)
- [ ] AI chat logs exported with `/export` and committed (e.g. `docs/ai-logs/`)
- [ ] Pushed to GitHub
