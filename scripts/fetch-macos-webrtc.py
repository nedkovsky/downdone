#!/usr/bin/env python3
"""Restore the pinned macOS arm64 WebRTC dependencies without Homebrew or Keychain."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
MODULE_MAP = 'module CLibDataChannel {\n    header "rtc/rtc.h"\n    export *\n}\n'


def sha256(path):
    with path.open('rb') as source:
        return hashlib.file_digest(source, 'sha256').hexdigest()


def verify_hash(path, expected):
    if not path.is_file() or sha256(path) != expected:
        raise ValueError(f'SHA-256 mismatch or missing file: {path}')


def verify_unsigned_macho_hash(path, expected):
    if not path.is_file():
        raise ValueError(f'Missing file: {path}')
    with tempfile.TemporaryDirectory(prefix='downdone-macho-') as temp:
        copy = Path(temp) / path.name
        shutil.copy2(path, copy)
        subprocess.run(['codesign', '--remove-signature', str(copy)], check=True)
        if sha256(copy) != expected:
            raise ValueError(f'Unsigned Mach-O SHA-256 mismatch: {path}')


def verify(destination, components):
    verify_hash(destination / 'libdatachannel.a', components['libdatachannel']['binarySHA256'])
    for name, checksum in components['libdatachannel']['headerSHA256'].items():
        verify_hash(destination / 'include' / name, checksum)
    framework = destination / 'OpenSSL.framework'
    verify_unsigned_macho_hash(
        framework / 'Versions/A/OpenSSL',
        components['openssl']['unsignedBinarySHA256'],
    )
    # Also validates all OpenSSL headers/resources sealed by its ad-hoc signature.
    subprocess.run(['codesign', '--verify', '--strict', str(framework)], check=True)


def archive(component, cache, name):
    target = cache / f'{name}.zip'
    if not target.exists():
        url = component['archiveURL']
        if not url.startswith('https://'):
            raise ValueError('Dependency archives must use HTTPS')
        print(f'Downloading {url}', flush=True)
        partial = target.with_suffix('.partial')
        try:
            with urllib.request.urlopen(url, timeout=120) as source, partial.open('wb') as out:
                if not source.url.startswith('https://'):
                    raise ValueError('Dependency download redirected away from HTTPS')
                shutil.copyfileobj(source, out)
            verify_hash(partial, component['archiveSHA256'])
            partial.replace(target)
        finally:
            partial.unlink(missing_ok=True)
    verify_hash(target, component['archiveSHA256'])
    print(f'{name}: archive SHA-256 OK', flush=True)
    return target


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--destination', type=Path, default=ROOT / 'Vendor/WebRTC')
    parser.add_argument('--archive-dir', type=Path, help='Optional archive cache (libdatachannel.zip, openssl.zip)')
    parser.add_argument('--verify-only', action='store_true')
    args = parser.parse_args()
    components = json.loads((ROOT / 'Vendor/bundled-components.json').read_text())['components']
    try:
        verify(args.destination, components)
    except (ValueError, subprocess.CalledProcessError):
        if args.verify_only:
            raise
    else:
        print('WebRTC: library, headers and OpenSSL.framework verified')
        return

    # Verify the complete staged tree before replacing only these dependency files.
    args.destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix='downdone-webrtc-', dir=args.destination.parent) as temp:
        work = Path(temp)
        cache = args.archive_dir or work / 'archives'
        cache.mkdir(parents=True, exist_ok=True)
        stage = work / 'stage'
        stage.mkdir()
        for name in ('libdatachannel', 'openssl'):
            component = components[name]
            source = archive(component, cache, name)
            extracted = work / name
            # Archives are authenticated before extraction; ditto preserves framework symlinks.
            subprocess.run(['ditto', '-x', '-k', str(source), str(extracted)], check=True)
            if name == 'libdatachannel':
                shutil.copy2(extracted / component['archiveLibrary'], stage / 'libdatachannel.a')
                shutil.copytree(extracted / component['archiveHeaders'], stage / 'include')
                (stage / 'include/module.modulemap').write_text(MODULE_MAP)
            else:
                framework = stage / 'OpenSSL.framework'
                shutil.copytree(extracted / component['archiveFramework'], framework, symlinks=True)
                binary = framework / 'Versions/A/OpenSSL'
                subprocess.run(['lipo', str(binary), '-thin', 'arm64', '-output', str(binary)], check=True)
                subprocess.run(['codesign', '--force', '--sign', '-', str(framework)], check=True)
        verify(stage, components)
        args.destination.mkdir(exist_ok=True)
        for source in stage.iterdir():
            target = args.destination / source.name
            if target.is_dir() and not target.is_symlink():
                shutil.rmtree(target)
            elif target.exists() or target.is_symlink():
                target.unlink()
            source.replace(target)
    verify(args.destination, components)
    print('WebRTC: restored and verified pinned macOS arm64 dependencies')


if __name__ == '__main__':
    main()
