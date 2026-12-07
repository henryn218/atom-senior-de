# Seeds

Small, static reference data only (public, non-pupil data).

| Seed | Grain | Contents |
|---|---|---|
| `ks2_scaled_score_conversion` | `(test_year, subject_code, raw_score)` | STA raw-mark → scaled-score (80–120) tables for KS2 GPS, reading and maths, 2024–2026 |
| `ks2_scaled_score_tests` | `(test_year, subject_code)` | Max raw mark and GOV.UK source URL for each test |

Both CSVs are **generated**, so don't edit them by hand. To refresh them, or to add a year to `YEARS`:

```bash
uv run python -I scripts/fetch_ks2_scaled_scores.py   # fetch, validate, rewrite CSVs (deterministic)
uv run dbt build -s ks2_scaled_score_conversion ks2_scaled_score_tests
```

Source: Standards and Testing Agency, "Key stage 2 tests: {year} scaled scores", GOV.UK.
Crown copyright, [Open Government Licence v3.0](https://www.nationalarchives.gov.uk/doc/open-government-licence/version/3/).
See the main README, "Reference data sources", for the URLs.
