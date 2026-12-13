#!/usr/bin/env python3
"""Ensure [program:run_mcp] logs to files, not /dev/stdout.

Standalone on purpose. Do not inline this into a shell heredoc: the last
attempt ate backslash-n literals and, under set -euo pipefail, would have
killed container startup.

Exit 0 and print "unchanged" when the block already points at the file logs.
Exit 0 and print "updated" after a rewrite. Never talks to supervisorctl.
Missing backup keys are inserted beside their sibling, not after the
following section's comment.
"""

from __future__ import annotations

import sys
from pathlib import Path

LOG_DIR = Path("/a0/usr/workdir/matrix-mcp-server/logs")
STDOUT = "/a0/usr/workdir/matrix-mcp-server/logs/run_mcp.log"
STDERR = "/a0/usr/workdir/matrix-mcp-server/logs/run_mcp.err.log"

WANTED = {
    "stdout_logfile": STDOUT,
    "stdout_logfile_maxbytes": "10MB",
    "stdout_logfile_backups": "5",
    "stderr_logfile": STDERR,
    "stderr_logfile_maxbytes": "10MB",
    "stderr_logfile_backups": "5",
}

# Insert a missing key immediately after the first anchor that is present.
INSERT_AFTER = {
    "stdout_logfile_maxbytes": "stdout_logfile",
    "stdout_logfile_backups": "stdout_logfile_maxbytes",
    "stderr_logfile_maxbytes": "stderr_logfile",
    "stderr_logfile_backups": "stderr_logfile_maxbytes",
}


def _section_end(lines: list[str], start: int) -> int:
    index = start + 1
    while index < len(lines) and not lines[index].strip().startswith("["):
        index += 1
    return index


def _key(line: str) -> str:
    stripped = line.strip()
    if "=" not in stripped or stripped.startswith("#"):
        return ""
    return stripped.split("=", 1)[0]


def rewrite(text: str) -> tuple[str, bool]:
    lines = text.splitlines(keepends=True)
    try:
        start = next(i for i, line in enumerate(lines) if line.strip() == "[program:run_mcp]")
    except StopIteration:
        raise SystemExit("enforce-run-mcp-logging: no [program:run_mcp] block")
    end = _section_end(lines, start)
    block = lines[start:end]
    present = {_key(line) for line in block if _key(line) in WANTED}
    changed = False
    rewritten: list[str] = []
    for line in block:
        key = _key(line)
        if key in WANTED:
            replacement = f"{key}={WANTED[key]}\n"
            if line != replacement:
                changed = True
            rewritten.append(replacement)
        else:
            rewritten.append(line if line.endswith("\n") else line + "\n")
        for missing, anchor in INSERT_AFTER.items():
            if missing in present or key != anchor:
                continue
            rewritten.append(f"{missing}={WANTED[missing]}\n")
            present.add(missing)
            changed = True
    still_missing = [key for key in WANTED if key not in present]
    if still_missing:
        # Keep a trailing comment with the following section, not this one.
        insert_at = len(rewritten)
        while insert_at > 1 and (
            rewritten[insert_at - 1].strip() == "" or rewritten[insert_at - 1].lstrip().startswith("#")
        ):
            insert_at -= 1
        for key in still_missing:
            rewritten.insert(insert_at, f"{key}={WANTED[key]}\n")
            insert_at += 1
            changed = True
    if not changed:
        return text, False
    return "".join(lines[:start] + rewritten + lines[end:]), True


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: enforce-run-mcp-logging.py CONF", file=sys.stderr)
        return 2
    path = Path(sys.argv[1])
    LOG_DIR.mkdir(parents=True, exist_ok=True)
    updated, changed = rewrite(path.read_text())
    if not changed:
        print("unchanged")
        return 0
    path.write_text(updated)
    print("updated")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
