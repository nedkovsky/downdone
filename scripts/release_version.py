#!/usr/bin/env python3
"""Resolve public and package versions and check release metadata in CI."""
import argparse
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]


def version_parts(version):
    number = r'(0|[1-9][0-9]*)'
    match = re.fullmatch(rf'{number}\.{number}(?:\.{number})?', version)
    if not match:
        raise ValueError('Expected version X.Y or X.Y.Z without leading zeroes')
    major, minor, patch = (int(part or '0') for part in match.groups())
    if minor > 99 or patch > 99:
        raise ValueError('Minor and patch must be 0..99 to keep build numbers increasing')
    if not any((major, minor, patch)):
        raise ValueError('Build number must be positive')
    return major, minor, patch


def package_version(version):
    major, minor, patch = version_parts(version)
    return f'{major}.{minor}.{patch}'


def public_version(version):
    major, minor, patch = version_parts(version)
    return f'{major}.{minor}.{patch}' if patch else f'{major}.{minor}'


def build_number(version):
    major, minor, patch = version_parts(version)
    return major * 10000 + minor * 100 + patch


def project_setting(key):
    text = (ROOT / 'DownDone.xcodeproj/project.pbxproj').read_text()
    values = set(re.findall(r'\b' + key + r'\s*=\s*([^;]+);', text))
    if len(values) != 1:
        raise ValueError(f'{key} must match in every Xcode configuration: {values}')
    return values.pop().strip()


def check_versions(tag):
    version = project_setting('MARKETING_VERSION')
    if version != package_version(version):
        raise ValueError('macOS bundle version must use X.Y.Z')
    if tag != f'v{public_version(version)}':
        raise ValueError('Tag must match the public version, omitting a zero patch')
    if project_setting('CURRENT_PROJECT_VERSION') != str(build_number(version)):
        raise ValueError('CURRENT_PROJECT_VERSION must equal major*10000 + minor*100 + patch')
    app = ROOT / 'windows/apps/downdone-win'
    for path in (app / 'package.json', app / 'package-lock.json', app / 'src-tauri/tauri.conf.json'):
        data = json.loads(path.read_text())
        if data['version'] != version:
            raise ValueError(f'Version differs in {path}')
        if 'packages' in data and data['packages']['']['version'] != version:
            raise ValueError(f'Root package version differs in {path}')
    cargo = (app / 'src-tauri/Cargo.toml').read_text().split('[package]', 1)[1].split('\n[', 1)[0]
    if not re.search(r'^version\s*=\s*"' + re.escape(version) + r'"\s*$', cargo, re.M):
        raise ValueError('Cargo.toml version differs')
    lock = (ROOT / 'windows/Cargo.lock').read_text()
    if f'name = "downdone-win"\nversion = "{version}"' not in lock:
        raise ValueError('Cargo.lock version differs')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--version')
    parser.add_argument('--build', type=int)
    parser.add_argument('--check-tag')
    parser.add_argument('--public', action='store_true', help='Print the public version only')
    args = parser.parse_args()
    try:
        version = package_version(args.version or project_setting('MARKETING_VERSION'))
        computed = build_number(version)
        build = args.build if args.build is not None else computed
        if build < 1:
            raise ValueError('Build number must be positive')
        if args.check_tag:
            check_versions(args.check_tag)
    except ValueError as error:
        parser.error(str(error))
    if args.public:
        print(public_version(version))
    else:
        print(version, build)


if __name__ == '__main__':
    main()
