"""Build the KS2 raw-to-scaled-score seeds from the official GOV.UK tables.

The Standards and Testing Agency (STA) publishes, each July, a table per KS2 test
converting a pupil's raw mark into a scaled score (80-120). This script fetches
those pages, parses the HTML tables, validates them, and writes two seed CSVs:

    seeds/ks2_scaled_score_conversion.csv  grain: (test_year, subject_code, raw_score)
    seeds/ks2_scaled_score_tests.csv       grain: (test_year, subject_code)

Re-running it produces byte-identical files (sorted, no timestamps), so the seeds
can be regenerated and diffed. Standard library only.

Usage:
    uv run python -I scripts/fetch_ks2_scaled_scores.py

Source content is Crown copyright, published under the Open Government Licence v3.0.
"""

from __future__ import annotations

import csv
import re
import sys
import urllib.request
from html.parser import HTMLParser
from pathlib import Path

YEARS = [2024, 2025, 2026]
URL_TEMPLATE = (
    "https://www.gov.uk/government/publications/key-stage-2-tests-{year}-scaled-scores/"
    "{year}-key-stage-2-scaled-score-conversion-tables"
)

# GOV.UK section heading -> (subject_code, max raw mark across the test papers)
SUBJECTS = {
    "English grammar, punctuation and spelling": ("gps", 70),
    "English reading": ("reading", 50),
    "Mathematics": ("maths", 110),
}

MIN_SCALED, MAX_SCALED = 80, 120
SEEDS_DIR = Path(__file__).resolve().parent.parent / "seeds"


class _TableParser(HTMLParser):
    """Collect table rows, keyed by the most recent <h2> heading."""

    def __init__(self) -> None:
        super().__init__()
        self.tables: dict[str, list[list[str]]] = {}
        self._heading: str | None = None
        self._in_h2 = False
        self._row: list[str] | None = None
        self._cell: str | None = None

    def handle_starttag(self, tag, attrs):
        if tag == "h2":
            self._in_h2, self._heading = True, ""
        elif tag == "tr":
            self._row = []
        elif tag in ("td", "th"):
            self._cell = ""

    def handle_endtag(self, tag):
        if tag == "h2":
            self._in_h2 = False
            self._heading = self._heading.strip()
        elif tag in ("td", "th") and self._row is not None:
            self._row.append(" ".join(self._cell.split()))
            self._cell = None
        elif tag == "tr" and self._row is not None:
            self.tables.setdefault(self._heading, []).append(self._row)
            self._row = None

    def handle_data(self, data):
        if self._in_h2:
            self._heading += data
        if self._cell is not None:
            self._cell += data


def _fetch(url: str) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": "ks2-seed-builder"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        return resp.read().decode("utf-8")


def _parse_rows(rows: list[list[str]]) -> dict[int, int | None]:
    """Turn table rows into {raw_score: scaled_score or None}."""
    header, *body = rows
    if [h.lower() for h in header] != ["raw score", "scaled score"]:
        raise ValueError(f"unexpected header {header}")
    out: dict[int, int | None] = {}
    for raw, scaled in body:
        m = re.fullmatch(r"(\d+)(?:\s*-\s*(\d+))?", raw)
        if not m:
            raise ValueError(f"unparseable raw score {raw!r}")
        lo, hi = int(m.group(1)), int(m.group(2) or m.group(1))
        value = None if scaled.lower() == "no scaled score" else int(scaled)
        for r in range(lo, hi + 1):
            if r in out:
                raise ValueError(f"duplicate raw score {r}")
            out[r] = value
    return out


def _validate(year: int, code: str, max_raw: int, table: dict[int, int | None]) -> None:
    where = f"{year} {code}"
    if sorted(table) != list(range(max_raw + 1)):
        raise ValueError(f"{where}: raw scores are not exactly 0..{max_raw}")
    scored = [table[r] for r in sorted(table) if table[r] is not None]
    if not scored:
        raise ValueError(f"{where}: no scaled scores")
    if min(scored) < MIN_SCALED or max(scored) > MAX_SCALED:
        raise ValueError(f"{where}: scaled score outside {MIN_SCALED}-{MAX_SCALED}")
    if any(b < a for a, b in zip(scored, scored[1:])):
        raise ValueError(f"{where}: scaled score decreases as raw score rises")
    first_scored = min(r for r, s in table.items() if s is not None)
    if any(table[r] is None for r in range(first_scored, max_raw + 1)):
        raise ValueError(f"{where}: gap in scaled scores above the minimum mark")


def main() -> int:
    conversion_rows, test_rows = [], []
    for year in YEARS:
        url = URL_TEMPLATE.format(year=year)
        parser = _TableParser()
        parser.feed(_fetch(url))
        for heading, (code, max_raw) in SUBJECTS.items():
            if heading not in parser.tables:
                raise ValueError(f"{year}: section {heading!r} not found at {url}")
            table = _parse_rows(parser.tables[heading])
            _validate(year, code, max_raw, table)
            test_rows.append([year, code, heading, max_raw, url])
            conversion_rows += [
                [year, code, raw, "" if s is None else s] for raw, s in sorted(table.items())
            ]

    conversion_rows.sort(key=lambda r: (r[0], r[1], r[2]))
    test_rows.sort(key=lambda r: (r[0], r[1]))

    for name, header, rows in [
        (
            "ks2_scaled_score_conversion.csv",
            ["test_year", "subject_code", "raw_score", "scaled_score"],
            conversion_rows,
        ),
        (
            "ks2_scaled_score_tests.csv",
            ["test_year", "subject_code", "subject_name", "max_raw_score", "source_url"],
            test_rows,
        ),
    ]:
        with open(SEEDS_DIR / name, "w", newline="", encoding="utf-8") as f:
            writer = csv.writer(f, lineterminator="\n")
            writer.writerow(header)
            writer.writerows(rows)
        print(f"wrote {len(rows)} rows to seeds/{name}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
