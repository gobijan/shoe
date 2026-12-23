#!/usr/bin/env python3
"""Reads url.regex from foot.ini, escapes it and writes it to foot.ini.5.scd"""

import re
from pathlib import Path


def find_commented_default(lines: list[str], section: str, option: str) -> str:
    after_section = lines[lines.index(f"[{section}]") + 1 :]
    pattern = re.compile(rf"# {option}\s*=\s*(.*)")
    return next(
        match.group(1) for line in after_section if (match := pattern.match(line))
    )


def scdoc_escape(text: str) -> str:
    return text.replace("\\", "\\\\").replace("*", "\\*").replace("_", "\\_")


def update_default(scdoc: str, section: str, option: str, default: str) -> str:
    anchor = (
        "("
        + re.escape(f"[AUTO-GENERATED from {section}.{option}]")
        + ".+\n\tDefault: ).+"
    )
    updated, count = re.subn(
        anchor,
        lambda match: match.group(1) + f"_{scdoc_escape(default)}_",
        scdoc,
        flags=re.MULTILINE,
    )
    assert count == 1
    return updated


if __name__ == "__main__":
    ini_lines = Path("foot.ini").read_text().splitlines()
    ini_scd = Path("doc/foot.ini.5.scd")
    scdoc = ini_scd.read_text()

    url_regex = find_commented_default(ini_lines, "url", "regex")
    updated_scdoc = update_default(scdoc, "url", "regex", url_regex)

    ini_scd.write_text(updated_scdoc)
