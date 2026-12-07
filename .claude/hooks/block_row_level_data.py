#!/usr/bin/env python3
"""PreToolUse guard: keep row-level pupil data out of Claude's context and logs.

Backstop for the permission rules in .claude/settings.json. Those rules match on
command prefixes, so `bq --project_id=x head ...` slips past `Bash(bq head:*)`, and
remote MCP tool names are not all known in advance. This hook matches on patterns.

Decisions:
  deny -> commands/tools that return table rows (bq head, dbt show, MCP execute_sql...)
  ask  -> bq query (not --dry_run), BigQuery client code: user confirms it is aggregate-only
"""

import json
import re
import sys

SEG = r"[^|;&\n]*"  # stay within one shell command segment

BASH_DENY = [
    (rf"\bbq\b{SEG}\b(head|extract|cp)\b", "bq head/extract/cp return or copy raw rows"),
    (rf"\bdbt\b{SEG}\bshow\b", "dbt show returns model rows"),
    (
        rf"\b(cat|head|tail|less|more|bat|column|csvlook|jq){SEG}\.(parquet|jsonl|avro)\b",
        "reading data export files",
    ),
]

FILE_READERS = re.compile(r"\b(cat|head|tail|less|more|bat|column|csvlook|awk|sed|grep|cut|sort|wc|python3?)\b")
CSV_PATH = re.compile(r"[\w./~-]+\.csv\b", re.IGNORECASE)

BASH_ASK = [
    (rf"\bbq\b{SEG}\bquery\b(?!{SEG}--dry_run)", "bq query: confirm it returns only aggregates/schema"),
    (rf"\bdbt\b{SEG}\brun-operation\b", "dbt run-operation can print query results"),
    (
        r"(google\.cloud\s*(import\s*)?bigquery|google\.cloud\.bigquery|pandas_gbq|bigframes|read_gbq)",
        "BigQuery client code: confirm it only fetches aggregates",
    ),
]

# MCP tools that execute SQL or return row-level data.
MCP_DENY = re.compile(
    r"(execute_sql|run_query|\bquery\b|_query$|query_metrics|forecast|ask_data_insights|"
    r"analyze_contribution|text_to_sql|^show$|preview|sample|read_rows|get_table_data|"
    r"get_cell_outputs|dimension_values|conversational)",
    re.IGNORECASE,
)

READ_DENY = re.compile(r"\.(parquet|jsonl|avro)$|^(?!.*/seeds/).*\.csv$", re.IGNORECASE)


def respond(decision: str, reason: str) -> None:
    print(
        json.dumps(
            {
                "hookSpecificOutput": {
                    "hookEventName": "PreToolUse",
                    "permissionDecision": decision,
                    "permissionDecisionReason": f"[data governance] {reason}. "
                    "Work with schemas, metadata and aggregates only (see .claude/CLAUDE.md).",
                }
            }
        )
    )
    sys.exit(0)


def main() -> None:
    event = json.load(sys.stdin)
    tool = event.get("tool_name", "")
    tool_input = event.get("tool_input", {}) or {}

    if tool == "Bash":
        cmd = tool_input.get("command", "")
        for pattern, reason in BASH_DENY:
            if re.search(pattern, cmd):
                respond("deny", reason)
        # CSVs: seeds/ hold public reference data (e.g. GOV.UK lookups); anything else may be an export.
        if FILE_READERS.search(cmd) and any("seeds/" not in m for m in CSV_PATH.findall(cmd)):
            respond("deny", "reading CSV data outside seeds/")
        for pattern, reason in BASH_ASK:
            if re.search(pattern, cmd):
                respond("ask", reason)
    elif tool == "Read":
        if READ_DENY.search(tool_input.get("file_path", "")):
            respond("deny", "reading a data file")
    elif tool.startswith("mcp__"):
        if MCP_DENY.search(tool.split("__", 2)[-1]):
            respond("deny", f"MCP tool {tool} can return row-level data")

    sys.exit(0)  # no opinion: normal permission rules apply


if __name__ == "__main__":
    main()
