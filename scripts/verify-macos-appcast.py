#!/usr/bin/env python3
"""Validate the current Sparkle feed against the packaged application and archive."""
import argparse
import base64
from pathlib import Path
import plistlib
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
    expected_url = info['SUFeedURL'].split('/releases/')[0] + f'/releases/download/{args.tag}/{archive.name}'
    if enclosure is None or enclosure.get('url') != expected_url or enclosure.get('length') != str(archive.stat().st_size):
        raise SystemExit('Appcast URL/length differs from archive')
    signature = base64.b64decode(enclosure.get(SPARKLE + 'edSignature', ''), validate=True)
    if len(signature) != 64:
        raise SystemExit('Missing or invalid EdDSA signature')
    # Sparkle generate_appcast verifies signing against the app's embedded public
    # key. Independently verify the resulting signature with macOS CryptoKit too.
    import subprocess
    subprocess.run(['swift', str(Path(__file__).with_name('verify-sparkle-signature.swift')),
                    str(archive), info['SUPublicEDKey'], base64.b64encode(signature).decode()], check=True)
    print(f'Sparkle appcast: {version} / {build}, URL, size, EdDSA signature OK')


if __name__ == '__main__':
    main()
