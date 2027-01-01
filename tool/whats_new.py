#!/usr/bin/env python3
"""Checks WHATS_NEW.md and prints it as store text, or as Markdown.

Usage: python3 tool/whats_new.py [--markdown] [--changed-since TAG]
"""
import argparse
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SECTIONS = ["New", "Improved", "Fixed"]
# Google Play allows 500 characters; the App Store allows 4,000.
LIMIT = 500
LINE_LIMIT = 100


def parse(text):
    """Returns ({section: [items]}, [problems])."""
    text = re.sub(r"<!--.*?-->", "", text, flags=re.S)
    found, problems, items = {}, [], None
    for line in filter(None, map(str.strip, text.splitlines())):
        if line.startswith("## "):
            name = line[3:].strip()
            if name not in SECTIONS:
                problems.append(f'Unknown section "{name}": use {", ".join(SECTIONS)}')
            elif name in found:
                problems.append(f'Section "{name}" appears twice')
            items = found.setdefault(name, [])
        elif line.startswith("- ") and items is not None:
            item = line[2:].strip()
            if len(item) > LINE_LIMIT:
                problems.append(f"Over {LINE_LIMIT} characters: {item}")
            if re.search(r"[*_`<>\[\]]|https?://", item):
                problems.append(f"Use plain text, stores show no formatting or links: {item}")
            if item.endswith("."):
                problems.append(f"Leave out the final full stop: {item}")
            items.append(item)
        else:
            problems.append(f'Expected "## Section" or "- item": {line}')
    order = [name for name in found if name in SECTIONS]
    if order != sorted(order, key=SECTIONS.index):
        problems.append(f'Order the sections {", ".join(SECTIONS)}')
    problems += [f'Section "{name}" is empty' for name in found if not found[name]]
    if not found:
        problems.append("Nothing written yet")
    return found, problems


def render(found, markdown=False):
    title, bullet = ("## {}\n", "- ") if markdown else ("{}", "• ")
    return "\n\n".join(
        "\n".join([title.format(name), *(bullet + item for item in items)])
        for name, items in found.items()
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--markdown", action="store_true")
    parser.add_argument("--changed-since", metavar="TAG")
    options = parser.parse_args()
    found, problems = parse((ROOT / "WHATS_NEW.md").read_text(encoding="utf-8"))
    size = len(render(found))
    if size > LIMIT:
        problems.append(f"{size} characters, but Google Play allows {LIMIT}")
    if options.changed_since:
        old = subprocess.run(
            ["git", "-C", str(ROOT), "show", f"{options.changed_since}:WHATS_NEW.md"],
            capture_output=True, text=True, encoding="utf-8",
        )
        if old.returncode == 0 and parse(old.stdout)[0] == found:
            problems.append(f"Still the text of {options.changed_since}. Describe this release")
    if problems:
        sys.exit("\n".join(f"WHATS_NEW.md: {problem}" for problem in problems))
    print(render(found, options.markdown))


if __name__ == "__main__":
    main()
