#!/usr/bin/env python3
"""Validate platform-specific install README guides, DMG layout, and NSIS configuration."""

import json
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
MAC_DIR = ROOT / "docs/install/macos"
WIN_DIR = ROOT / "docs/install/windows"
DMG_SETTINGS = ROOT / "scripts/dmg/settings.json"
TAURI_CONF = ROOT / "windows/apps/downdone-win/src-tauri/tauri.conf.json"
NSIS_HOOKS = ROOT / "windows/apps/downdone-win/src-tauri/nsis/hooks.nsh"

EXPECTED_FILES = {
    "English.txt",
    "Русский.txt",
    "简体中文.txt",
    "繁體中文.txt",
    "Español.txt",
    "Deutsch.txt",
    "Français.txt",
    "Italiano.txt",
    "Nederlands.txt",
    "Polski.txt",
    "Português (Brasil).txt",
    "Türkçe.txt",
    "Українська.txt",
    "Bahasa Indonesia.txt",
    "Tiếng Việt.txt",
    "日本語.txt",
    "한국어.txt",
}

TAURI_BUILTIN_NSIS_LANGUAGES = {
    "Arabic",
    "Bulgarian",
    "Dutch",
    "English",
    "Farsi",
    "French",
    "German",
    "Hebrew",
    "Italian",
    "Japanese",
    "Korean",
    "Norwegian",
    "Portuguese",
    "PortugueseBR",
    "Russian",
    "SimpChinese",
    "Spanish",
    "SpanishInternational",
    "Swedish",
    "TradChinese",
    "Turkish",
    "Ukrainian",
    "Vietnamese",
}

FORBIDDEN_IN_MAC = re.compile(r"\b(?:Windows|SmartScreen)\b|\.exe\b", re.IGNORECASE)
FORBIDDEN_IN_WIN = re.compile(r"\b(?:macOS|Gatekeeper|Keychain)\b|\.dmg\b", re.IGNORECASE)


def fail(errors: list[str], msg: str) -> None:
    errors.append(msg)


def check_guides(directory: Path, platform: str, errors: list[str]) -> None:
    if not directory.is_dir():
        fail(errors, f"{platform}: missing directory {directory}")
        return

    actual = {p.name for p in directory.iterdir() if p.is_file()}
    if actual != EXPECTED_FILES:
        missing = sorted(EXPECTED_FILES - actual)
        extra = sorted(actual - EXPECTED_FILES)
        if missing:
            fail(errors, f"{platform}: missing files: {missing}")
        if extra:
            fail(errors, f"{platform}: unexpected files: {extra}")

    for name in sorted(EXPECTED_FILES & actual):
        path = directory / name
        raw = path.read_bytes()
        if not raw:
            fail(errors, f"{platform}/{name}: file is empty")
            continue
        try:
            text = raw.decode("utf-8")
        except UnicodeDecodeError as exc:
            fail(errors, f"{platform}/{name}: invalid UTF-8 ({exc})")
            continue

        if "*" in text:
            fail(errors, f"{platform}/{name}: contains leftover '*' emphasis marker")

        if platform == "macos":
            if b"\r" in raw:
                fail(errors, f"{platform}/{name}: expected LF line endings (found CR)")
            hit = FORBIDDEN_IN_MAC.search(text)
            if hit:
                fail(errors, f"{platform}/{name}: forbidden Windows reference {hit.group(0)!r}")
        else:
            if b"\r\n" not in raw or b"\n" in raw.replace(b"\r\n", b""):
                fail(errors, f"{platform}/{name}: expected CRLF line endings")
            hit = FORBIDDEN_IN_WIN.search(text)
            if hit:
                fail(errors, f"{platform}/{name}: forbidden macOS reference {hit.group(0)!r}")


def check_dmg(errors: list[str]) -> None:
    data = json.loads(DMG_SETTINGS.read_text(encoding="utf-8"))
    size = data.get("window", {}).get("size", {})
    width = size.get("width", 0)
    height = size.get("height", 0)
    if (width, height) != (600, 400):
        fail(errors, f"DMG settings: expected 600x400 window, got {width}x{height}")

    readme_items = [c for c in data.get("contents", []) if c.get("name") == "README"]
    if len(readme_items) != 1:
        fail(errors, "DMG settings: expected exactly one 'README' entry in contents")
    else:
        entry = readme_items[0]
        if entry.get("path") != "docs/install/macos":
            fail(errors, f"DMG settings: unexpected README path {entry.get('path')!r}")
        x, y = entry.get("x", -1), entry.get("y", -1)
        if not (0 <= x <= width and 0 <= y <= height):
            fail(errors, f"DMG settings: README position ({x}, {y}) outside {width}x{height}")

    try:
        from dmgbuild import core as dmgbuild_core
    except ImportError:
        return

    parsed = {}
    dmgbuild_core.load_json(str(DMG_SETTINGS), parsed)
    if ("docs/install/macos", "README") not in parsed.get("files", []):
        fail(errors, f"dmgbuild.load_json: missing ('docs/install/macos', 'README') in files={parsed.get('files')}")
    if "README" not in parsed.get("icon_locations", {}):
        fail(errors, "dmgbuild.load_json: missing 'README' in icon_locations")


def check_windows_installer(errors: list[str]) -> None:
    conf = json.loads(TAURI_CONF.read_text(encoding="utf-8"))
    resources = conf.get("bundle", {}).get("resources", {})
    if resources.get("../../../../docs/install/windows/*.txt") != "README/":
        fail(errors, "tauri.conf.json: bundle.resources must map '../../../../docs/install/windows/*.txt' -> 'README/'")

    nsis = conf.get("bundle", {}).get("windows", {}).get("nsis", {})
    langs = nsis.get("languages")
    if not isinstance(langs, list) or not langs:
        fail(errors, "tauri.conf.json: bundle.windows.nsis.languages must be a non-empty list")
    else:
        unknown = [lang for lang in langs if lang not in TAURI_BUILTIN_NSIS_LANGUAGES]
        if unknown:
            fail(errors, f"tauri.conf.json: unsupported built-in NSIS languages: {unknown}")

    hooks = NSIS_HOOKS.read_text(encoding="utf-8")
    for snippet in (
        "!macro NSIS_HOOK_PREFINISHPAGE",
        '!define MUI_FINISHPAGE_LINK "README (Install & Setup Guide)"',
        '!define MUI_FINISHPAGE_LINK_LOCATION "$INSTDIR\\README"',
        "SHChangeNotify",
    ):
        if snippet not in hooks:
            fail(errors, f"nsis/hooks.nsh: missing required snippet: {snippet}")
    for forbidden in ("MUI_FINISHPAGE_SHOWREADME", "MUI_FINISHPAGE_RUN"):
        if forbidden in hooks:
            fail(errors, f"nsis/hooks.nsh: must not override {forbidden}")


def main() -> int:
    errors: list[str] = []
    check_guides(MAC_DIR, "macos", errors)
    check_guides(WIN_DIR, "windows", errors)
    check_dmg(errors)
    check_windows_installer(errors)

    if errors:
        print("INSTALL GUIDES CHECK FAILED:")
        for err in errors:
            print(f"  - {err}")
        return 1

    print(
        f"INSTALL GUIDES CHECK PASSED: {len(EXPECTED_FILES)} macOS guides, "
        f"{len(EXPECTED_FILES)} Windows guides, DMG settings, tauri.conf.json, and NSIS hooks valid."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
