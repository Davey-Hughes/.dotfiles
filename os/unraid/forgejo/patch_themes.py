#!/usr/bin/env python3
"""Backfill CSS custom properties that Forgejo 15 defines but a third-party theme omits.

Catppuccin/Evergarden target Gitea and predate Forgejo's --steel-*, --color-ansi-*,
--color-console-* additions. Undefined vars render as invalid-at-computed-value
(notably the CI log console), so we append the polarity-matched Forgejo defaults.
"""
import re
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).parent / "themes"
OUT = Path(__file__).parent / "dist"

DECL = re.compile(r"(--[A-Za-z0-9_-]+)\s*:\s*([^;{}]+);")

# theme file -> polarity of the Forgejo base to borrow defaults from
TARGETS = {
    "theme-dracula.css": "dark",
    "theme-alucard.css": "light",
    "theme-gruvbox.css": "dark",
    "theme-catppuccin-mocha-mauve.css": "dark",
    "theme-catppuccin-macchiato-mauve.css": "dark",
    "theme-catppuccin-frappe-mauve.css": "dark",
    "theme-catppuccin-latte-mauve.css": "light",
    "theme-evergarden-winter-purple.css": "dark",
    "theme-evergarden-spring-purple.css": "dark",
    "theme-evergarden-fall-purple.css": "dark",
    "theme-evergarden-summer-purple.css": "light",
}
# @import wrappers: no :root of their own, nothing to patch
PASSTHROUGH = ["theme-draculalucard.css", "theme-catppuccin-mauve-auto.css"]


def declarations(path):
    """name -> value, last declaration wins (approximates the cascade within one file)."""
    out = {}
    for name, value in DECL.findall(path.read_text()):
        out[name] = value.strip()
    return out


def main():
    bases = {p: declarations(HERE / f"theme-forgejo-{p}.css") for p in ("dark", "light")}
    for polarity, decls in bases.items():
        if not decls:
            sys.exit(f"FATAL: theme-forgejo-{polarity}.css parsed to 0 declarations")
        print(f"base {polarity}: {len(decls)} vars")

    OUT.mkdir(exist_ok=True)
    print()

    for fname, polarity in TARGETS.items():
        src = HERE / fname
        if not src.exists():
            sys.exit(f"FATAL: missing source {src}")
        base = bases[polarity]
        have = set(declarations(src))
        missing = [n for n in base if n not in have]

        text = src.read_text()
        if missing:
            block = "\n".join(f"  {n}: {base[n]};" for n in missing)
            text += (
                f"\n\n/* --- backfilled from Forgejo 15 theme-forgejo-{polarity}.css "
                f"({len(missing)} vars this theme does not define) --- */\n"
                f":root {{\n{block}\n}}\n"
            )
        (OUT / fname).write_text(text)

        # verify: nothing left undefined, braces balanced
        after = set(declarations(OUT / fname))
        still = [n for n in base if n not in after]
        balanced = text.count("{") == text.count("}")
        status = "OK" if not still and balanced else "FAIL"
        print(f"{status:4}  {fname:42} +{len(missing):3} backfilled, "
              f"{len(still)} still missing, braces_balanced={balanced}")
        if still or not balanced:
            sys.exit(1)

    for fname in PASSTHROUGH:
        shutil.copy(HERE / fname, OUT / fname)
        print(f"OK    {fname:42} (@import wrapper, copied verbatim)")

    print(f"\n{len(TARGETS) + len(PASSTHROUGH)} files written to {OUT}")


if __name__ == "__main__":
    main()
