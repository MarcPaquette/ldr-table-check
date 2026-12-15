#!/usr/bin/env python3
"""Print every SELECT statement documented in the given files, NUL-separated.

- Markdown: statements inside ```sql fenced blocks.
- SQL script: the indented example queries in the RUN section of the header
  comment (lines starting with "--     ").
Statements that aren't SELECTs (e.g. DROP VIEW) are skipped.
"""
import re
import sys


def statements(text):
    # Statements end with ";" at the end of a line (a ";" inside a string
    # literal, e.g. string_agg(x, '; '), doesn't end a statement).
    for stmt in re.split(r";[ \t]*$", text, flags=re.M):
        body = "\n".join(l for l in stmt.splitlines() if not l.strip().startswith("--")).strip()
        if body.upper().startswith("SELECT"):
            yield stmt.strip() + ";"


for path in sys.argv[1:]:
    text = open(path).read()
    if path.endswith(".md"):
        blocks = re.findall(r"```sql\n(.*?)```", text, flags=re.S)
    else:
        header = text.split("\nDROP VIEW", 1)[0]
        run = re.search(r"^-- RUN\n-- -+\n(.*?)^-- -+\n", header, flags=re.S | re.M)
        section = run.group(1) if run else ""
        lines = [l[len("--     "):] for l in section.splitlines() if l.startswith("--     ")]
        blocks = ["\n".join(lines)]
    for block in blocks:
        for stmt in statements(block):
            sys.stdout.write(stmt + "\0")
