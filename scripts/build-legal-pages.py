#!/usr/bin/env python3
"""Render the repository's legal notices for the signaling site's strict CSP."""
import argparse
import html
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
DOCUMENTS = {"privacy": "PRIVACY.md", "trademarks": "TRADEMARKS.md", "branding": "BRANDING.md"}


def inline(text):
    text = html.escape(text)
    text = re.sub(r"`([^`]+)`", r"<code>\1</code>", text)

    def link(match):
        label, target = match.groups()
        if target == "Vendor/LICENSES/":
            target = "https://github.com/nedkovsky/downdone/tree/main/Vendor/LICENSES"
        elif target in DOCUMENTS.values():
            target = "/" + next(slug for slug, filename in DOCUMENTS.items() if filename == target)
        if not target.startswith(("https://", "mailto:", "/")):
            raise ValueError(f"Unsupported legal link: {target}")
        return f'<a href="{target}">{label}</a>'

    return re.sub(r"\[([^\]]+)\]\(([^)]+)\)", link, text)


def render(markdown):
    blocks = []
    for block in markdown.strip().split("\n\n"):
        if block.startswith("# "):
            blocks.append(f"<h1>{inline(block[2:])}</h1>")
        elif block.startswith("## "):
            blocks.append(f"<h2>{inline(block[3:])}</h2>")
        elif block.startswith("- "):
            blocks.append("<ul>" + "".join(f"<li>{inline(line[2:])}</li>" for line in block.splitlines()) + "</ul>")
        else:
            blocks.append(f"<p>{inline(block)}</p>")
    return "\n".join(blocks)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true")
    args = parser.parse_args()
    for slug, filename in DOCUMENTS.items():
        source = (ROOT / filename).read_text()
        title = html.escape(source.splitlines()[0][2:])
        page = f'''<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <meta name="referrer" content="no-referrer">
  <meta name="color-scheme" content="dark light">
  <title>{title}</title>
  <link rel="icon" href="/favicon.ico" sizes="any">
  <link rel="icon" type="image/png" sizes="64x64" href="/assets/favicon.png">
  <link rel="apple-touch-icon" sizes="180x180" href="/assets/apple-touch-icon.png">
  <link rel="stylesheet" href="/assets/site-theme.css">
  <link rel="stylesheet" href="/assets/legal.css">
  <script src="/assets/site-theme.js"></script>
</head>
<body>
<main>
<nav aria-label="DownDone"><a href="/">DownDone</a> · <a href="/privacy">Privacy Policy</a> · <a href="/trademarks">Third-party notices</a></nav>
{render(source)}
</main>
</body>
</html>
'''
        target = ROOT / "Server/signaling/public" / f"{slug}.html"
        if args.check:
            if not target.exists() or target.read_text() != page:
                raise SystemExit(f"Regenerate {target.relative_to(ROOT)}: python3 scripts/build-legal-pages.py")
        else:
            target.write_text(page)
    print("Legal pages are up to date.")


if __name__ == "__main__":
    main()
