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

_TODO_

## Assumptions

_TODO_

## Step 3: Predicting GCSE results

_TODO_

## What I'd do next

_TODO_

## AI usage

Built with Claude Code. Chat logs are in `docs/ai-logs/`. Claude only saw schemas, metadata and aggregates, never row-level pupil data. See `.claude/CLAUDE.md` (data governance) and `.claude/hooks/block_row_level_data.py`.
