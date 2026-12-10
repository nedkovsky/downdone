#!/usr/bin/env python3
"""Restore the pinned macOS x86_64 vendor tree used by the Intel release job.

The Intel helpers and WebRTC libraries are built from source outside CI, so they
are published once as a dependency release asset instead of being rebuilt on
every run. The archive hash below pins the exact vendor tree.
"""
from __future__ import annotations

import hashlib
import json
import sys
import tarfile
import tempfile
import urllib.request
from pathlib import Path
from urllib.parse import urlparse

REPOSITORY = "nedkovsky/downdone"
DEPENDENCY_TAG = "deps-macos-x86_64-1"
ASSET = "vendor-macos-x86_64.tar.gz"
# SHA-256 of the published archive; update together with DEPENDENCY_TAG.
ARCHIVE_SHA256 = "35d8c6c8b28eb45dd9885331f45370736d30b88b6d49bc0ab8cc3f7e041d31e8"
ARCHIVE_URL = f"https://github.com/{REPOSITORY}/releases/download/{DEPENDENCY_TAG}/{ASSET}"

ROOT = Path(__file__).resolve().parent.parent
MANIFEST = ROOT / "Vendor" / "bundled-components-x86_64.json"
ALLOWED_PREFIXES = ("Vendor/Binaries/x86_64/", "Vendor/WebRTC/x86_64/")


def fail(message: str) -> None:
    print(f"ERROR: {message}", file=sys.stderr)
    raise SystemExit(1)


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def download(target: Path) -> None:
    parsed = urlparse(ARCHIVE_URL)
    if parsed.scheme != "https":
        fail("dependency archives must use HTTPS")
    print(f"Downloading {ARCHIVE_URL}", flush=True)
    with urllib.request.urlopen(ARCHIVE_URL, timeout=120) as response, target.open("wb") as out:
        while True:
            chunk = response.read(1024 * 1024)
            if not chunk:
                break
            out.write(chunk)


def extract(archive: Path) -> None:
    with tarfile.open(archive, "r:gz") as handle:
        members = []
        for member in handle.getmembers():
            name = member.name.lstrip("./")
            # macOS tar adds AppleDouble sidecars for extended attributes.
            if Path(name).name.startswith("._"):
                continue
            allowed = name.startswith(ALLOWED_PREFIXES) or any(
                prefix.startswith(f"{name}/") for prefix in ALLOWED_PREFIXES
            )
            if not allowed:
                fail(f"unexpected archive member: {member.name}")
            if member.issym():
                # Frameworks use relative symlinks (Versions/Current); reject
                # anything that could escape the restored tree.
                target = member.linkname
                if target.startswith("/") or ".." in target.split("/"):
                    fail(f"unsafe symlink target: {member.name} -> {target}")
            elif member.islnk() or not (member.isfile() or member.isdir()):
                fail(f"unsupported archive member: {member.name}")
            members.append(member)
        handle.extractall(ROOT, members=members, filter="fully_trusted")


def verify() -> None:
    manifest = json.loads(MANIFEST.read_text())
    for key, component in manifest["components"].items():
        binary = ROOT / component["binary"]
        if not binary.is_file():
            fail(f"missing restored component: {binary}")
        actual = sha256(binary)
        if actual != component["binarySHA256"]:
            fail(f"{key}: SHA-256 mismatch after restore ({actual})")
        print(f"{key}: SHA-256 OK", flush=True)
    for required in ("OpenSSL.framework/Versions/A/OpenSSL", "libdatachannel.a"):
        if not (ROOT / "Vendor" / "WebRTC" / "x86_64" / required).exists():
            fail(f"missing restored WebRTC dependency: {required}")
    print("x86_64 vendor tree restored and verified", flush=True)


def main() -> None:
    with tempfile.TemporaryDirectory() as work:
        archive = Path(work) / ASSET
        download(archive)
        actual = sha256(archive)
        if actual != ARCHIVE_SHA256:
            fail(f"archive SHA-256 mismatch: {actual}")
        extract(archive)
    verify()


if __name__ == "__main__":
    main()
