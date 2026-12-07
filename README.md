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

## Step 3: Predicting GCSE results

_TODO_

## What I'd do next

_TODO_

## AI usage

Built with Claude Code. Chat logs are in `docs/ai-logs/`. Claude only saw schemas, metadata and aggregates, never row-level pupil data. See `.claude/CLAUDE.md` (data governance) and `.claude/hooks/block_row_level_data.py`.
