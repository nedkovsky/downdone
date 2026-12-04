#!/usr/bin/env python3
"""Download verified Sparkle archives from recent public DownDone releases."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess

from release_version import build_number


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('repository')
    parser.add_argument('tag')
    parser.add_argument('destination', type=Path)
    args = parser.parse_args()
    try:
        if not args.tag.startswith('v'):
            raise ValueError('Expected a release tag such as v1.1 or v1.1.2')
        target_build = build_number(args.tag[1:])
    except ValueError as error:
        parser.error(str(error))
    args.destination.mkdir(parents=True, exist_ok=False)
    try:
        releases = json.loads(subprocess.check_output(
            ['gh', 'api', f'repos/{args.repository}/releases?per_page=30'], timeout=60,
        ))
    except (subprocess.SubprocessError, ValueError):
        print('::warning::Could not list previous releases for Sparkle deltas')
        return

    candidates = []
    for release in releases:
        tag = release['tag_name']
        if release['draft'] or release['prerelease'] or not tag.startswith('v'):
            continue
        version = tag[1:]
        try:
            build = build_number(version)
        except ValueError:
            continue
        if build >= target_build:
            continue
        archive = f'DownDone-{version}-arm64.zip'
        for asset in release['assets']:
            digest = asset.get('digest') or ''
            if asset['name'] == archive and re.fullmatch(r'sha256:[0-9a-f]{64}', digest):
                candidates.append((build, tag, archive, digest[7:]))
                break

    for _, tag, archive, expected_digest in sorted(candidates, reverse=True)[:3]:
        path = args.destination / archive
        try:
            subprocess.run(
                ['gh', 'release', 'download', tag, '--repo', args.repository,
                 '--pattern', archive, '--dir', str(args.destination)],
                check=True, timeout=180,
            )
            with path.open('rb') as source:
                actual_digest = hashlib.file_digest(source, 'sha256').hexdigest()
            if actual_digest != expected_digest:
                raise ValueError('checksum mismatch')
        except (OSError, subprocess.SubprocessError, ValueError) as error:
            path.unlink(missing_ok=True)
            print(f'::warning::Skipping Sparkle delta base {tag}: {error}')
        else:
            print(f'Verified Sparkle delta base {tag}')


if __name__ == '__main__':
    main()
