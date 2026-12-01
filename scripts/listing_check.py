#!/usr/bin/env python3
"""listing_check.py: counts the App Store fields in docs/store/LISTING.md against their limits.

Usage: python3 -I scripts/listing_check.py [path/to/LISTING.md]
Counts characters (Unicode code points), as App Store Connect does. Exits 1 if any field is over.
"""
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "docs/store/LISTING.md")
text = path.read_text(encoding="utf-8")


def section(title):
    m = re.search(rf"^## {re.escape(title)}[^\n]*\n(.*?)(?=^## |\Z)", text, re.S | re.M)
    if not m:
        sys.exit(f"listing_check: no section '{title}'")
    return m.group(1).strip()


def row(field):
    m = re.search(rf"^\| {re.escape(field)} \| (.*?) \| \d+ \|$", text, re.M)
    if not m:
        sys.exit(f"listing_check: no row '{field}'")
    return m.group(1)


keywords = re.search(r"```\n(.*?)\n```", section("Keywords"), re.S).group(1)
fields = [
    ("Name", row("Name"), 30),
    ("Subtitle", row("Subtitle"), 30),
    ("Promotional text", section("Promotional text"), 170),
    ("Description", section("Description"), 4000),
    ("Keywords", keywords, 100),
]

notes_path = path.with_name("REVIEW_NOTES.md")
if notes_path.exists():
    notes = re.search(r"<!-- notes:start -->\n(.*?)\n<!-- notes:end -->", notes_path.read_text(encoding="utf-8"), re.S)
    if not notes:
        sys.exit("listing_check: REVIEW_NOTES.md has no notes markers")
    fields.append(("Review notes", notes.group(1), 4000))

over = False
for name, value, limit in fields:
    n = len(value)
    flag = "OVER" if n > limit else "ok"
    over |= n > limit
    print(f"{name:17} {n:5} / {limit:<5} {flag}")

if " " in keywords or ",," in keywords or keywords != keywords.strip(","):
    print("Keywords: must be comma-separated with no spaces or empty entries")
    over = True
words = keywords.split(",")
if len(set(words)) != len(words):
    print("Keywords: repeated word")
    over = True
sys.exit(1 if over else 0)
