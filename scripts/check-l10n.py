#!/usr/bin/env python3
"""
check-l10n.py — validates DownDone localization integrity across Swift sources
and DownDone/Resources/Localizable.xcstrings.

Checks:
1. Every L10n.t / L10n.f / L10n.plural key in DownDone/**/*.swift exists in Localizable.xcstrings.
2. Every required language has a non-empty translated stringUnit or plural variations for every key.
3. Printf format specifiers (%@, %lld, %llu, %.1f, %1$@, etc.) match between `en` and every locale.
4. No unexpected Cyrillic UI string literals remain in DownDone/**/*.swift.
5. `xcstringstool compile` succeeds cleanly (unless --no-compile is passed).
"""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile

ALLOWED_CYRILLIC_FILES = {
    "DownDone/Utilities/Localization.swift",
    "DownDone/Services/AccountManager.swift",
    "DownDone/Services/CloudPublicResolvers.swift",
}

FMT_RE = re.compile(
    r"%(?:(\d+)\$)?(?:[-+ #0]*)(?:\d+)?(?:\.\d+)?(?:ll|l|h|hh|z|t|j)?([@diuoxXfFeEgGcCsSp])"
)
CYR_RE = re.compile(r"[А-Яа-яЁё]")
STR_RE = re.compile(r'"(?:[^"\\]|\\.)*"')
CALL_RE = re.compile(r'\bL10n\.(t|f|plural)\s*\(\s*"')


def extract_swift_string_literal(src: str, pos: int):
    i = pos + 1
    out = []
    while i < len(src):
        ch = src[i]
        if ch == "\\" and i + 1 < len(src):
            nxt = src[i + 1]
            if nxt == "n":
                out.append("\n"); i += 2
            elif nxt == "r":
                out.append("\r"); i += 2
            elif nxt == "t":
                out.append("\t"); i += 2
            elif nxt == '"':
                out.append('"'); i += 2
            elif nxt == "\\":
                out.append("\\"); i += 2
            elif nxt == "u" and i + 2 < len(src) and src[i + 2] == "{":
                end = src.find("}", i + 3)
                if end != -1:
                    out.append(chr(int(src[i + 3 : end], 16)))
                    i = end + 1
                else:
                    out.append(ch); i += 1
            else:
                out.append(nxt); i += 2
        elif ch == '"':
            return "".join(out), i + 1
        else:
            out.append(ch); i += 1
    return None, pos


def strip_line_comment(line: str) -> str:
    in_q = False
    esc = False
    out = []
    i = 0
    while i < len(line):
        c = line[i]
        if esc:
            out.append(c); esc = False; i += 1; continue
        if c == "\\" and in_q:
            out.append(c); esc = True; i += 1; continue
        if c == '"':
            in_q = not in_q; out.append(c); i += 1; continue
        if not in_q and c == "/" and i + 1 < len(line) and line[i + 1] == "/":
            break
        out.append(c); i += 1
    return "".join(out)


def fmt_sig(text: str):
    specs = []
    i = 0
    while i < len(text):
        if text[i] == "%":
            if i + 1 < len(text) and text[i + 1] == "%":
                i += 2
                continue
            m = FMT_RE.match(text, i)
            if m:
                pos = int(m.group(1)) if m.group(1) else None
                specs.append((pos, m.group(2)))
                i = m.end()
                continue
        i += 1
    out = []
    seq = 1
    for pos, ty in specs:
        idx = pos if pos is not None else seq
        seq += 1
        out.append((idx, ty))
    return sorted(out)


def scan_swift_sources(root: str):
    t_keys = {}
    plural_keys = set()
    unexpected_cyrillic = []

    for dp, _, fns in os.walk(root):
        for fn in sorted(fns):
            if not fn.endswith(".swift"):
                continue
            rel = os.path.join(dp, fn).replace(os.sep, "/")
            with open(rel, encoding="utf-8") as f:
                src = f.read()

            for m in CALL_RE.finditer(src):
                kind = m.group(1)
                key, end_pos = extract_swift_string_literal(src, m.end() - 1)
                if key is None:
                    continue
                if kind == "plural":
                    plural_keys.add(key)
                else:
                    rest = src[end_pos : end_pos + 240]
                    dm = re.match(r'\s*,\s*default\s*:\s*"', rest)
                    if dm:
                        dval, _ = extract_swift_string_literal(rest, dm.end() - 1)
                        t_keys[key] = dval
                    else:
                        t_keys.setdefault(key, key)

            if rel not in ALLOWED_CYRILLIC_FILES:
                for lineno, line in enumerate(src.splitlines(), 1):
                    s = line.strip()
                    if s.startswith("//") or s.startswith("*") or s.startswith("/*"):
                        continue
                    cleaned = strip_line_comment(line)
                    for sm in STR_RE.finditer(cleaned):
                        if CYR_RE.search(sm.group(0)):
                            unexpected_cyrillic.append((rel, lineno, sm.group(0)))

    return t_keys, plural_keys, unexpected_cyrillic


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument(
        "--languages",
        default="en,ru,zh-Hans,zh-Hant,es,de,fr,ja,ko,pt-BR,it,tr,pl,uk,nl,id,vi",
        help="Comma-separated list of required languages in Localizable.xcstrings",
    )
    parser.add_argument("--no-compile", action="store_true")
    args = parser.parse_args()

    languages = [x.strip() for x in args.languages.split(",") if x.strip()]
    xc_path = "DownDone/Resources/Localizable.xcstrings"
    with open(xc_path, encoding="utf-8") as f:
        xc = json.load(f)

    strings = xc.get("strings", {})
    t_keys, plural_keys, unexpected_cyr = scan_swift_sources("DownDone")

    errors = []

    if unexpected_cyr:
        errors.append(f"Found {len(unexpected_cyr)} unexpected Cyrillic literals in DownDone:")
        for rel, ln, lit in unexpected_cyr[:20]:
            errors.append(f"  {rel}:{ln}: {lit}")

    all_code_keys = set(t_keys.keys()) | plural_keys
    missing_in_xc = sorted(all_code_keys - set(strings.keys()))
    if missing_in_xc:
        errors.append(f"Missing {len(missing_in_xc)} code keys in {xc_path}:")
        for k in missing_in_xc[:20]:
            errors.append(f"  MISSING: {k!r}")

    unused_in_xc = sorted(set(strings.keys()) - all_code_keys)
    if unused_in_xc:
        errors.append(f"Unused {len(unused_in_xc)} keys in {xc_path}:")
        for k in unused_in_xc[:20]:
            errors.append(f"  UNUSED: {k!r}")

    for key in sorted(all_code_keys & set(strings.keys())):
        locs = strings[key].get("localizations", {})
        is_plural = key in plural_keys

        if is_plural:
            en_forms = locs.get("en", {}).get("variations", {}).get("plural", {})
            en_other = en_forms.get("other", {}).get("stringUnit", {}).get("value", key)
            en_sig = fmt_sig(en_other)
            for lang in languages:
                forms = locs.get(lang, {}).get("variations", {}).get("plural", {})
                if not forms or "other" not in forms:
                    errors.append(f"Plural key {key!r} missing variations for {lang}")
                    continue
                for cat, unit in forms.items():
                    val = unit.get("stringUnit", {}).get("value", "")
                    if not val:
                        errors.append(f"Plural key {key!r} empty {lang}.{cat}")
                    elif fmt_sig(val) != en_sig:
                        errors.append(
                            f"Plural placeholder mismatch for {key!r} ({lang}.{cat}): {fmt_sig(val)} != {en_sig}"
                        )
        else:
            en_val = locs.get("en", {}).get("stringUnit", {}).get("value", t_keys[key])
            en_sig = fmt_sig(en_val)
            for lang in languages:
                val = locs.get(lang, {}).get("stringUnit", {}).get("value", "")
                if not val:
                    errors.append(f"Key {key!r} missing translation for {lang}")
                elif fmt_sig(val) != en_sig:
                    errors.append(
                        f"Placeholder mismatch for {key!r} ({lang}): {fmt_sig(val)} != {en_sig} | {val!r}"
                    )

    # Guard against accidental untranslated English fallbacks in non-English locales
    for lang in languages:
        if lang == "en":
            continue
        same_long = 0
        total_long = 0
        for key in sorted(set(t_keys.keys()) & set(strings.keys())):
            locs = strings[key].get("localizations", {})
            en_val = locs.get("en", {}).get("stringUnit", {}).get("value", t_keys[key])
            tr_val = locs.get(lang, {}).get("stringUnit", {}).get("value", "")
            if len(en_val) > 12:
                total_long += 1
                if tr_val == en_val:
                    same_long += 1
        if total_long > 0 and (same_long / total_long) > 0.05:
            errors.append(
                f"Locale {lang} appears untranslated: {same_long}/{total_long} long strings identical to English"
            )

    if not args.no_compile and not errors:
        with tempfile.TemporaryDirectory(prefix="downdone-l10n-") as tmpdir:
            cmd = [
                "xcrun",
                "xcstringstool",
                "compile",
                xc_path,
                "--output-directory",
                tmpdir,
            ]
            for lang in languages:
                cmd.extend(["--language", lang])
            env = os.environ.copy()
            if os.path.isdir("/Applications/Xcode.app/Contents/Developer"):
                env.setdefault("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
            res = subprocess.run(cmd, env=env, capture_output=True, text=True)
            if res.returncode != 0:
                errors.append(f"xcstringstool compile failed:\n{res.stderr or res.stdout}")

    if errors:
        print("L10N CHECK FAILED:")
        for e in errors[:50]:
            print(e)
        sys.exit(1)

    print(
        f"L10N CHECK PASSED: {len(t_keys)} strings, {len(plural_keys)} plurals, "
        f"{len(languages)} languages ({', '.join(languages)}), 0 missing, 0 mismatches."
    )


if __name__ == "__main__":
    main()
