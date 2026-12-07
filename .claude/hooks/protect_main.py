#!/usr/bin/env python3
"""PreToolUse guard: all work goes through feature branches and PRs (see .claude/CLAUDE.md).

Denies:
  - git commit / merge / rebase / cherry-pick / reset / revert while the checked-out branch is main
  - git push that targets main (explicit refspec, or a bare push from main)
  - gh pr merge (the user reviews and merges)
"""

import json
import re
import subprocess
import sys

PROTECTED = {"main", "master"}
SEG = r"[^|;&\n]*"


def deny(reason: str) -> None:
    print(json.dumps({"hookSpecificOutput": {
        "hookEventName": "PreToolUse",
        "permissionDecision": "deny",
        "permissionDecisionReason": f"[git workflow] {reason}. Work in a worktree on a feature branch "
        "and open a PR to main (see .claude/CLAUDE.md).",
    }}))
    sys.exit(0)


def current_branch(cwd: str) -> str:
    try:
        return subprocess.run(["git", "-C", cwd, "branch", "--show-current"],
                              capture_output=True, text=True, timeout=5).stdout.strip()
    except Exception:
        return ""


def main() -> None:
    event = json.load(sys.stdin)
    if event.get("tool_name") != "Bash":
        sys.exit(0)
    cmd = event.get("tool_input", {}).get("command", "")
    cwd = event.get("cwd") or "."

    # Respect a leading `cd <dir> &&` / `git -C <dir>` when resolving the branch.
    m = re.match(r"\s*cd\s+(\"[^\"]+\"|'[^']+'|\S+)\s*&&", cmd)
    if m:
        cwd = m.group(1).strip("\"'")
    m = re.search(r"\bgit\s+-C\s+(\"[^\"]+\"|'[^']+'|\S+)", cmd)
    if m:
        cwd = m.group(1).strip("\"'")

    # Ignore quoted text (commit messages, PR bodies, -m "...") so prose mentioning
    # these commands is not mistaken for running them.
    cmd = re.sub(r'"(?:[^"\\]|\\.)*"|\'[^\']*\'', '""', cmd)

    if re.search(rf"\bgh\b{SEG}\bpr\s+merge\b", cmd):
        deny("PRs are merged by the user, not Claude")

    branch = current_branch(cwd)
    on_protected = branch in PROTECTED

    if on_protected and re.search(rf"\bgit\b{SEG}\b(commit|merge|rebase|cherry-pick|revert|reset|am)\b", cmd):
        deny(f"history-changing git command on protected branch '{branch}'")

    for push in re.findall(rf"\bgit\b{SEG}\bpush\b({SEG})", cmd):
        args = [a for a in push.split() if not a.startswith("-")]
        refspecs = args[1:]  # args[0] is the remote
        if any(r.lstrip("+").split(":")[-1].removeprefix("refs/heads/") in PROTECTED for r in refspecs):
            deny("push targets a protected branch")
        if on_protected and not refspecs:
            deny(f"bare push from protected branch '{branch}'")

    sys.exit(0)


if __name__ == "__main__":
    main()
