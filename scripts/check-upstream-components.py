#!/usr/bin/env python3
"""
Check upstream releases for DownDone bundled components and update
Vendor/components-manifest.json if newer verified versions are available.

Zero external Python dependencies (uses stdlib urllib, zipfile, hashlib, json).
"""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import sys
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]
MANIFEST_PATH = ROOT / "Vendor/components-manifest.json"
USER_AGENT = "DownDone-Component-Updater/1.0"


def http_get(url: str, max_bytes: int = 300 * 1024 * 1024) -> bytes:
    headers = {"User-Agent": USER_AGENT}
    token = os.environ.get("GITHUB_TOKEN")
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=60) as resp:
        data = bytearray()
        while True:
            chunk = resp.read(65536)
            if not chunk:
                break
            data.extend(chunk)
            if len(data) > max_bytes:
                raise RuntimeError(f"Response from {url} exceeded {max_bytes} bytes")
        return bytes(data)


def http_json(url: str) -> dict:
    return json.loads(http_get(url, max_bytes=2 * 1024 * 1024).decode("utf-8"))


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def parse_version_tuple(version: str) -> tuple[int, ...]:
    nums = [int(x) for x in re.findall(r"[0-9]+", version)]
    return tuple(nums) if nums else (0,)


def is_newer(candidate: str, current: str) -> bool:
    a = parse_version_tuple(candidate)
    b = parse_version_tuple(current)
    n = max(len(a), len(b))
    a_pad = a + (0,) * (n - len(a))
    b_pad = b + (0,) * (n - len(b))
    return a_pad > b_pad


def extract_zip_member_sha256(archive_bytes: bytes, member_suffix: str) -> tuple[str, str]:
    with tempfile.NamedTemporaryFile(suffix=".zip") as tmp:
        tmp.write(archive_bytes)
        tmp.flush()
        with zipfile.ZipFile(tmp.name, "r") as zf:
            matches = [
                info
                for info in zf.infolist()
                if not info.is_dir()
                and (info.filename == member_suffix or info.filename.endswith("/" + member_suffix))
            ]
            if len(matches) != 1:
                raise RuntimeError(f"Expected 1 match for {member_suffix} in archive, found {len(matches)}")
            info = matches[0]
            if info.filename.startswith("/") or ".." in Path(info.filename).parts:
                raise RuntimeError(f"Unsafe zip member path: {info.filename}")
            member_bytes = zf.read(info.filename)
            return info.filename, sha256_bytes(member_bytes)


def parse_sha256sums(text: str) -> dict[str, str]:
    result = {}
    for line in text.splitlines():
        parts = line.strip().split()
        if len(parts) >= 2 and re.fullmatch(r"[0-9a-fA-F]{64}", parts[0]):
            name = parts[1].lstrip("*")
            result[name] = parts[0].lower()
    return result


def check_rclone(manifest: dict, updates: list[str]) -> None:
    rel = http_json("https://api.github.com/repos/rclone/rclone/releases/latest")
    if rel.get("draft") or rel.get("prerelease"):
        return
    tag = str(rel.get("tag_name", "")).strip()
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        return
    version = tag[1:]
    sums_text = http_get(f"https://downloads.rclone.org/{tag}/SHA256SUMS", max_bytes=256 * 1024).decode("utf-8")
    sums = parse_sha256sums(sums_text)

    targets = [
        ("macos-arm64", f"rclone-{tag}-osx-arm64.zip", f"rclone-{tag}-osx-arm64/rclone"),
        ("windows-x64", f"rclone-{tag}-windows-amd64.zip", "rclone.exe"),
    ]
    for platform, filename, member in targets:
        cur = manifest["platforms"][platform]["rclone"]
        if not is_newer(version, cur["version"]):
            continue
        expected_archive_sha = sums.get(filename)
        if not expected_archive_sha:
            print(f"Skipping rclone {version} for {platform}: missing from SHA256SUMS", file=sys.stderr)
            continue
        url = f"https://downloads.rclone.org/{tag}/{filename}"
        archive = http_get(url, max_bytes=cur["sizeLimit"])
        actual_archive_sha = sha256_bytes(archive)
        if actual_archive_sha != expected_archive_sha:
            raise RuntimeError(f"rclone {filename} SHA256 mismatch")
        exact_member, binary_sha = extract_zip_member_sha256(archive, member)
        cur["version"] = version
        cur["url"] = url
        cur["archiveSha256"] = actual_archive_sha
        cur["binarySha256"] = binary_sha
        cur["archiveMember"] = exact_member if platform == "macos-arm64" else "rclone.exe"
        updates.append(f"{platform}/rclone: -> {version}")


def check_ytdlp(manifest: dict, updates: list[str]) -> None:
    rel = http_json("https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest")
    if rel.get("draft") or rel.get("prerelease"):
        return
    version = str(rel.get("tag_name", "")).strip()
    if not re.fullmatch(r"[0-9]{4}\.[0-9]{2}\.[0-9]{2}(?:\.[0-9]{1,3})?", version):
        return
    base = f"https://github.com/yt-dlp/yt-dlp/releases/download/{version}"
    sums = parse_sha256sums(http_get(f"{base}/SHA2-256SUMS", max_bytes=256 * 1024).decode("utf-8"))

    for platform, asset in [("macos-arm64", "yt-dlp_macos"), ("windows-x64", "yt-dlp.exe")]:
        cur = manifest["platforms"][platform]["yt-dlp"]
        if not is_newer(version, cur["version"]):
            continue
        expected = sums.get(asset)
        if not expected:
            continue
        url = f"{base}/{asset}"
        data = http_get(url, max_bytes=cur["sizeLimit"])
        actual = sha256_bytes(data)
        if actual != expected:
            raise RuntimeError(f"yt-dlp {asset} SHA256 mismatch")
        cur["version"] = version
        cur["url"] = url
        cur["archiveSha256"] = actual
        cur["binarySha256"] = actual
        cur["archiveMember"] = None
        updates.append(f"{platform}/yt-dlp: -> {version}")


def check_quickjs(manifest: dict, updates: list[str]) -> None:
    rel = http_json("https://api.github.com/repos/quickjs-ng/quickjs/releases/latest")
    if rel.get("draft") or rel.get("prerelease"):
        return
    tag = str(rel.get("tag_name", "")).strip()
    if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", tag):
        return
    version = tag[1:]
    assets = {a["name"]: a for a in rel.get("assets", [])}
    for platform, asset_name in [("macos-arm64", "qjs-darwin-arm64"), ("windows-x64", "qjs-windows-x86_64.exe")]:
        cur = manifest["platforms"][platform]["quickjs"]
        if not is_newer(version, cur["version"]):
            continue
        asset = assets.get(asset_name)
        if not asset:
            continue
        url = f"https://github.com/quickjs-ng/quickjs/releases/download/{tag}/{asset_name}"
        data = http_get(url, max_bytes=cur["sizeLimit"])
        actual = sha256_bytes(data)
        cur["version"] = version
        cur["url"] = url
        cur["archiveSha256"] = actual
        cur["binarySha256"] = actual
        cur["archiveMember"] = None
        updates.append(f"{platform}/quickjs: -> {version}")


def check_windows_ffmpeg(manifest: dict, updates: list[str]) -> None:
    rel = http_json("https://api.github.com/repos/GyanD/codexffmpeg/releases/latest")
    if rel.get("draft") or rel.get("prerelease"):
        return
    version = str(rel.get("tag_name", "")).strip()
    if not re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", version):
        return
    cur_ffmpeg = manifest["platforms"]["windows-x64"]["ffmpeg"]
    if not is_newer(version, cur_ffmpeg["version"]):
        return
    asset_name = f"ffmpeg-{version}-full_build.zip"
    assets = {a["name"]: a for a in rel.get("assets", [])}
    if asset_name not in assets:
        return
    url = f"https://github.com/GyanD/codexffmpeg/releases/download/{version}/{asset_name}"
    archive = http_get(url, max_bytes=cur_ffmpeg["sizeLimit"])
    archive_sha = sha256_bytes(archive)
    _, ffmpeg_bin_sha = extract_zip_member_sha256(archive, "ffmpeg.exe")
    _, ffprobe_bin_sha = extract_zip_member_sha256(archive, "ffprobe.exe")
    for comp, bin_sha, exe in [("ffmpeg", ffmpeg_bin_sha, "ffmpeg.exe"), ("ffprobe", ffprobe_bin_sha, "ffprobe.exe")]:
        entry = manifest["platforms"]["windows-x64"][comp]
        entry["version"] = version
        entry["url"] = url
        entry["archiveSha256"] = archive_sha
        entry["binarySha256"] = bin_sha
        entry["archiveMember"] = exe
        updates.append(f"windows-x64/{comp}: -> {version}")


def check_macos_ffmpeg(manifest: dict, updates: list[str]) -> None:
    # martin-riedl.de publishes latest release metadata JSON for macOS arm64 static builds.
    try:
        meta = http_json("https://ffmpeg.martin-riedl.de/api/v1/release/macos/arm64")
    except Exception as exc:
        print(f"Skipping macOS ffmpeg check (API unreachable): {exc}", file=sys.stderr)
        return
    version_raw = str(meta.get("version", "")).strip()
    m = re.match(r"([0-9]+\.[0-9]+(?:\.[0-9]+)?)", version_raw)
    if not m:
        return
    version = m.group(1)
    cur_ffmpeg = manifest["platforms"]["macos-arm64"]["ffmpeg"]
    if not is_newer(version, cur_ffmpeg["version"]):
        return
    for comp in ("ffmpeg", "ffprobe"):
        info = meta.get(comp)
        if not isinstance(info, dict) or not info.get("url"):
            continue
        url = str(info["url"])
        if not url.startswith("https://ffmpeg.martin-riedl.de/"):
            continue
        entry = manifest["platforms"]["macos-arm64"][comp]
        archive = http_get(url, max_bytes=entry["sizeLimit"])
        archive_sha = sha256_bytes(archive)
        exact_member, bin_sha = extract_zip_member_sha256(archive, comp)
        entry["version"] = version
        entry["url"] = url
        entry["archiveSha256"] = archive_sha
        entry["binarySha256"] = bin_sha
        entry["archiveMember"] = exact_member
        updates.append(f"macos-arm64/{comp}: -> {version}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--write", action="store_true", help="Write updated Vendor/components-manifest.json")
    parser.add_argument("--summary-file", help="Optional path to write markdown summary of updates")
    args = parser.parse_args()

    manifest = json.loads(MANIFEST_PATH.read_text(encoding="utf-8"))
    updates: list[str] = []

    for checker in (check_rclone, check_ytdlp, check_quickjs, check_windows_ffmpeg, check_macos_ffmpeg):
        try:
            checker(manifest, updates)
        except Exception as exc:
            print(f"WARNING: {checker.__name__} failed: {exc}", file=sys.stderr)

    if not updates:
        print("All components in Vendor/components-manifest.json are up to date.")
        return 0

    manifest["revision"] = int(manifest["revision"]) + 1
    manifest["publishedAt"] = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    summary = "Updated components:\n" + "\n".join(f"- {item}" for item in updates) + "\n"
    print(summary)

    if args.write:
        MANIFEST_PATH.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    if args.summary_file:
        Path(args.summary_file).write_text(summary, encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
