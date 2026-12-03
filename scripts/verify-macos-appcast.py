#!/usr/bin/env python3
"""Validate the current Sparkle feed against the packaged application and archive."""
import argparse
import base64
from pathlib import Path
import plistlib
import re
import subprocess
import xml.etree.ElementTree as ET
import zipfile

from release_version import build_number

SPARKLE = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('tag')
    parser.add_argument('assets', type=Path)
    args = parser.parse_args()
    version = args.tag.removeprefix('v')
    if args.tag != f'v{version}':
        parser.error('Expected vX.Y.Z')
    build = str(build_number(version))
    archive = args.assets / f'DownDone-{version}-arm64.zip'
    with zipfile.ZipFile(archive) as source:
        info = plistlib.loads(source.read('DownDone.app/Contents/Info.plist'))
    if info['CFBundleShortVersionString'] != version or info['CFBundleVersion'] != build:
        raise SystemExit('Archive version differs from release')
    if info['SUAllowsAutomaticUpdates'] is not False:
        raise SystemExit('Updates must require user confirmation')
    items = ET.parse(args.assets / 'appcast.xml').findall('./channel/item')
    if len(items) != 1:
        raise SystemExit('Expected exactly one update item')
    item = items[0]
    enclosure = item.find('enclosure')
    if item.findtext(SPARKLE + 'version') != build or item.findtext(SPARKLE + 'shortVersionString') != version:
        raise SystemExit('Appcast version differs from release')
    url_prefix = info['SUFeedURL'].split('/releases/')[0] + f'/releases/download/{args.tag}/'
    verify_enclosure(enclosure, archive, url_prefix, info['SUPublicEDKey'])

    delta_paths = set()
    for delta in item.findall(SPARKLE + 'deltas/enclosure'):
        source_build = delta.get(SPARKLE + 'deltaFrom', '')
        if not re.fullmatch(r'[1-9][0-9]*', source_build) or int(source_build) >= int(build):
            raise SystemExit('Invalid Sparkle delta source build')
        path = args.assets / f'DownDone{build}-{source_build}.delta'
        if path in delta_paths:
            raise SystemExit('Duplicate Sparkle delta source build')
        verify_enclosure(delta, path, url_prefix, info['SUPublicEDKey'])
        delta_paths.add(path)
    if delta_paths != set(args.assets.glob('*.delta')):
        raise SystemExit('Release delta files differ from the appcast')
    print(f'Sparkle appcast: {version} / {build}, full archive and {len(delta_paths)} deltas verified')


def verify_enclosure(enclosure, archive, url_prefix, public_key):
    if enclosure is None or enclosure.get('url') != url_prefix + archive.name:
        raise SystemExit(f'Invalid appcast URL for {archive.name}')
    if not archive.is_file() or enclosure.get('length') != str(archive.stat().st_size):
        raise SystemExit(f'Invalid appcast size for {archive.name}')
    signature = enclosure.get(SPARKLE + 'edSignature', '')
    if len(base64.b64decode(signature, validate=True)) != 64:
        raise SystemExit(f'Missing or invalid EdDSA signature for {archive.name}')
    subprocess.run(['swift', str(Path(__file__).with_name('verify-sparkle-signature.swift')),
                    str(archive), public_key, signature], check=True)


if __name__ == '__main__':
    main()
