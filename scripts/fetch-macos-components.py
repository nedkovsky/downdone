#!/usr/bin/env python3
"""Restore and verify all pinned macOS arm64 CLI components (Vendor/Binaries)."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import tarfile
import tempfile
import urllib.request
import zipfile

ROOT = Path(__file__).resolve().parents[1]

BINARIES = [
    ("rclone", "rclone", "zip"),
    ("aria2", "aria2c", "targz"),
    ("yt-dlp", "yt-dlp", "raw"),
    ("ffmpeg", "ffmpeg", "zip"),
    ("ffprobe", "ffprobe", "zip"),
    ("quickjs", "qjs", "raw"),
]


def sha256(path: Path) -> str:
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def verify_file(path: Path, expected: str) -> None:
    if not path.is_file() or path.is_symlink() or sha256(path) != expected:
        raise ValueError(f"SHA-256 mismatch or missing file: {path}")


def aria2_dylibs(components: dict) -> dict[str, str]:
    bundled = components["aria2"]["dependencies"]["bundled"]
    return {k: v for k, v in bundled.items() if k.endswith(".dylib")}


def verify_all(dest: Path, components: dict) -> None:
    for comp_key, exe_name, _ in BINARIES:
        verify_file(dest / exe_name, components[comp_key]["binarySHA256"])
    for dylib, digest in aria2_dylibs(components).items():
        verify_file(dest / "dylibs" / dylib, digest)


def download_verified(url: str, expected_sha: str, target: Path) -> None:
    if not url.startswith("https://"):
        raise ValueError(f"Component URL must use HTTPS: {url}")
    print(f"Downloading {url}", flush=True)
    partial = target.with_suffix(target.suffix + ".partial")
    try:
        req = urllib.request.Request(url, headers={"User-Agent": "DownDone-CI/1.0"})
        with urllib.request.urlopen(req, timeout=180) as source, partial.open("wb") as out:
            if not source.url.startswith("https://"):
                raise ValueError("Component download redirected away from HTTPS")
            shutil.copyfileobj(source, out)
        verify_file(partial, expected_sha)
        partial.replace(target)
    finally:
        partial.unlink(missing_ok=True)


def extract_zip_member(archive_path: Path, member: str, target: Path) -> None:
    with zipfile.ZipFile(archive_path) as zf:
        names = zf.namelist()
        if member not in names:
            raise ValueError(f"Expected member {member!r} not found in {archive_path.name}")
        info = zf.getinfo(member)
        if info.is_dir() or (info.external_attr >> 16) & 0o170000 == 0o120000:
            raise ValueError(f"Unsafe zip member: {member!r}")
        with zf.open(info) as src, target.open("wb") as dst:
            shutil.copyfileobj(src, dst)
    os.chmod(target, 0o755)


def extract_aria2_targz(archive_path: Path, stage: Path, dylib_hashes: dict[str, str]) -> None:
    expected_members = {"aria2c"} | {f"dylibs/{name}" for name in dylib_hashes}
    found: set[str] = set()
    (stage / "dylibs").mkdir(parents=True, exist_ok=True)
    with tarfile.open(archive_path, "r:gz") as tf:
        for member in tf.getmembers():
            name = member.name.lstrip("./")
            if name not in expected_members:
                raise ValueError(f"Unexpected tar member: {member.name!r}")
            if not member.isfile():
                raise ValueError(f"Non-regular tar member: {member.name!r}")
            out_path = stage / name
            extracted = tf.extractfile(member)
            if extracted is None:
                raise ValueError(f"Failed to read tar member: {member.name!r}")
            with extracted, out_path.open("wb") as dst:
                shutil.copyfileobj(extracted, dst)
            os.chmod(out_path, 0o755)
            found.add(name)
    if found != expected_members:
        raise ValueError(f"Missing tar members: {sorted(expected_members - found)}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--destination", type=Path, default=ROOT / "Vendor/Binaries")
    parser.add_argument("--verify-only", action="store_true")
    args = parser.parse_args()

    components = json.loads((ROOT / "Vendor/bundled-components.json").read_text())["components"]
    try:
        verify_all(args.destination, components)
    except ValueError:
        if args.verify_only:
            raise
    else:
        print("Components: all 6 binaries and 6 dylibs verified")
        return

    args.destination.mkdir(parents=True, exist_ok=True)
    (args.destination / "dylibs").mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="downdone-bins-", dir=args.destination.parent) as temp:
        work = Path(temp)
        stage = work / "stage"
        stage.mkdir()

        for comp_key, exe_name, kind in BINARIES:
            comp = components[comp_key]
            target_bin = args.destination / exe_name
            if comp_key == "aria2":
                try:
                    verify_file(target_bin, comp["binarySHA256"])
                    for dylib, digest in aria2_dylibs(components).items():
                        verify_file(args.destination / "dylibs" / dylib, digest)
                    print(f"{comp_key}: already verified")
                    continue
                except ValueError:
                    pass
            else:
                try:
                    verify_file(target_bin, comp["binarySHA256"])
                    print(f"{comp_key}: already verified")
                    continue
                except ValueError:
                    pass

            url = comp["upstreamArchiveURL"]
            archive_sha = comp["upstreamArchiveSHA256"]
            archive_file = work / f"{comp_key}.download"
            download_verified(url, archive_sha, archive_file)

            if kind == "raw":
                out_path = stage / exe_name
                shutil.copy2(archive_file, out_path)
                os.chmod(out_path, 0o755)
                verify_file(out_path, comp["binarySHA256"])
                out_path.replace(target_bin)
            elif kind == "zip":
                member = comp.get("binarySubpath", exe_name)
                out_path = stage / exe_name
                extract_zip_member(archive_file, member, out_path)
                verify_file(out_path, comp["binarySHA256"])
                out_path.replace(target_bin)
            elif kind == "targz":
                dylibs = aria2_dylibs(components)
                extract_aria2_targz(archive_file, stage, dylibs)
                verify_file(stage / "aria2c", comp["binarySHA256"])
                for dylib, digest in dylibs.items():
                    verify_file(stage / "dylibs" / dylib, digest)
                (stage / "aria2c").replace(target_bin)
                for dylib in dylibs:
                    (stage / "dylibs" / dylib).replace(args.destination / "dylibs" / dylib)

            print(f"{comp_key}: restored and SHA-256 verified", flush=True)

    verify_all(args.destination, components)
    print("Components: all 6 binaries and 6 dylibs restored and verified")


if __name__ == "__main__":
    main()
