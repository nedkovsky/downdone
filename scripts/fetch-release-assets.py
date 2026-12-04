#!/usr/bin/env python3
"""Fetch the locally signed macOS release artifacts and verify their manifest."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import urllib.request
import xml.etree.ElementTree as ET


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tag')
    parser.add_argument('--output', type=Path, default=Path('release-assets'))
    args = parser.parse_args()
    if not re.fullmatch(r'v\d+\.\d+(?:\.\d+)?', args.tag):
        raise SystemExit('Expected a release tag such as v1.1 or v1.1.2')
    manifest = json.loads(Path(f'.github/releases/{args.tag}.json').read_text())
    if manifest['tag'] != args.tag:
        raise SystemExit('Manifest tag mismatch')
    args.output.mkdir(parents=True, exist_ok=True)
    assets = {}
    for item in manifest['assets']:
        name = item['name']
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', name) or name in assets:
            raise SystemExit('Invalid or duplicate artifact name')
        expected_url = f'https://dd.denbych.com/download/releases/{args.tag}/{name}'
        if item['url'] != expected_url or not re.fullmatch(r'[a-f0-9]{64}', item['sha256']):
            raise SystemExit('Invalid artifact URL or checksum')
        if not isinstance(item['size'], int) or not 0 < item['size'] <= 1024 ** 3:
            raise SystemExit('Invalid artifact size')
        target = args.output / name
        temp = target.with_suffix(target.suffix + '.partial')
        digest, size = hashlib.sha256(), 0
        try:
            with urllib.request.urlopen(expected_url, timeout=120) as response, temp.open('wb') as output:
                while chunk := response.read(1024 * 1024):
                    size += len(chunk)
                    if size > item['size']:
                        raise ValueError(f'Unexpected size: {name}')
                    digest.update(chunk)
                    output.write(chunk)
            if size != item['size'] or digest.hexdigest() != item['sha256']:
                raise ValueError(f'Checksum mismatch: {name}')
            temp.replace(target)
        finally:
            temp.unlink(missing_ok=True)
        assets[name] = item
        print(f'Verified {name}: {size} bytes')
    namespace = {'sparkle': 'http://www.andymatuschak.org/xml-namespaces/sparkle'}
    items = ET.parse(args.output / 'appcast.xml').findall('./channel/item')
    if len(items) != 1 or items[0].findtext('sparkle:version', namespaces=namespace) != str(manifest['build']):
        raise SystemExit('Appcast build mismatch')
    prefix = f'https://github.com/nedkovsky/downdone/releases/download/{args.tag}/'
    for enclosure in items[0].iter('enclosure'):
        url = enclosure.get('url', '')
        name = url.removeprefix(prefix)
        if not url.startswith(prefix) or name not in assets:
            raise SystemExit('Appcast refers to an unpublished artifact')
        if int(enclosure.get('length', '0')) != assets[name]['size']:
            raise SystemExit('Appcast artifact size mismatch')
        if not enclosure.get(f'{{{namespace["sparkle"]}}}edSignature'):
            raise SystemExit('Missing update signature')


if __name__ == '__main__':
    main()
