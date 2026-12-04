#!/usr/bin/env python3
"""Record checksums for optional, manually staged macOS release assets."""
import argparse
import hashlib
import json
from pathlib import Path
import re
from release_version import build_number, public_version


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version', required=True)
    parser.add_argument('--build', type=int)
    parser.add_argument('assets', nargs='+', type=Path)
    args = parser.parse_args()
    try:
        computed = build_number(args.version)
        version = public_version(args.version)
    except ValueError as error:
        parser.error(str(error))
    args.build = args.build if args.build is not None else computed
    if args.build < 1:
        parser.error('Expected a positive build number')
    tag = f'v{version}'
    assets = []
    for path in args.assets:
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', path.name):
            raise SystemExit(f'Invalid artifact name: {path.name}')
        with path.open('rb') as source:
            checksum = hashlib.file_digest(source, 'sha256').hexdigest()
        assets.append({'name': path.name, 'url': f'https://dd.denbych.com/download/releases/{tag}/{path.name}',
                       'sha256': checksum, 'size': path.stat().st_size})
    if len({item['name'] for item in assets}) != len(assets):
        raise SystemExit('Duplicate artifact names')
    manifest = {'tag': tag, 'version': version, 'build': args.build, 'assets': assets}
    target = Path(__file__).resolve().parents[1] / '.github/releases' / f'{tag}.json'
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(manifest, indent=2) + '\n')
    print(f'Release workflow manifest: {target}')


if __name__ == '__main__':
    main()
