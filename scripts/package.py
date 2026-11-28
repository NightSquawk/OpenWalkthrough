#!/usr/bin/env python3
"""Create desktop and self-hosting packages from the built viewer, without a native SDK."""
import argparse
import json
import os
import pathlib
import plistlib
import re
import shutil
import subprocess
import tarfile
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SUPPORTED = ('linux-amd64', 'linux-arm64', 'windows-amd64', 'windows-arm64', 'darwin-arm64', 'darwin-amd64')


def sync_viewer():
    source = ROOT / 'viewer/dist'
    if not (source / 'index.html').is_file():
        raise SystemExit('Build the viewer first: cd viewer && npm ci && npm run build')
    target = ROOT / 'desktop/assets'
    for previous in target.iterdir():
        if previous.name == 'placeholder.txt':
            continue
        if previous.is_dir():
            shutil.rmtree(previous)
        else:
            previous.unlink()
    shutil.copytree(source, target, dirs_exist_ok=True)


def module_notices(destination):
    subprocess.run(['go', 'mod', 'download'], cwd=ROOT, check=True)
    listing = subprocess.check_output(['go', 'list', '-m', '-json', 'all'], cwd=ROOT, text=True).strip()
    decoder = json.JSONDecoder()
    while listing:
        module, end = decoder.raw_decode(listing)
        listing = listing[end:].lstrip()
        if module.get('Main') or 'Dir' not in module:
            continue
        path = pathlib.Path(module['Dir'])
        for source in path.iterdir():
            if source.is_file() and source.name.upper().split('.')[0] in {'LICENSE', 'COPYING', 'NOTICE', 'PATENTS'}:
                output = destination / module['Path'] / source.name
                output.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(source, output)


def portable_owner(info):
    info.uid = info.gid = 0
    info.uname = info.gname = ''
    return info


def build(target, version, artifacts):
    system, arch = target.split('-')
    suffix = '.exe' if system == 'windows' else ''
    env = dict(os.environ, GOOS=system, GOARCH=arch, CGO_ENABLED='0')
    with tempfile.TemporaryDirectory(prefix='openwalkthrough-') as tmp:
        package = pathlib.Path(tmp) / f'OpenWalkthrough-{version}-{target}'
        package.mkdir()
        binary_dir = package
        if system == 'darwin':
            content = package / 'OpenWalkthrough.app/Contents'
            binary_dir = content / 'MacOS'
            binary_dir.mkdir(parents=True)
            (content / 'Info.plist').write_bytes(plistlib.dumps({
                'CFBundleName': 'OpenWalkthrough', 'CFBundleIdentifier': 'tech.nightsquawk.openwalkthrough.desktop',
                'CFBundleExecutable': 'OpenWalkthrough', 'CFBundlePackageType': 'APPL',
                'CFBundleShortVersionString': version, 'CFBundleVersion': version,
                'LSMinimumSystemVersion': '12.0', 'LSApplicationCategoryType': 'public.app-category.photography'}))
        for source, output in [('desktop', binary_dir / ('OpenWalkthrough' + suffix)),
                               ('server', package / ('openwalkthrough-server' + suffix))]:
            flags = '-s -w'
            if system == 'windows' and source == 'desktop':
                flags += ' -H=windowsgui'
            subprocess.run(['go', 'build', '-trimpath', '-buildvcs=false', '-ldflags', flags, '-o', str(output), './'+source], cwd=ROOT, env=env, check=True)
        if system == 'darwin' and shutil.which('codesign'):
            subprocess.run(['codesign', '--force', '--sign', '-', str(content.parent)], check=True)
        shutil.copytree(ROOT / 'viewer/dist', package / 'viewer/dist')
        shutil.copy2(ROOT / 'LICENSE', package / 'LICENSE')
        module_notices(package / 'licenses')
        shutil.copy2(ROOT / 'README.md', package / 'README.md')
        if (ROOT/'server/README.md').exists():
            shutil.copy2(ROOT/'server/README.md',package/'SELF-HOSTING.md')
        if system == 'linux':
            archive = artifacts / (package.name+'.tar.gz')
            with tarfile.open(archive, 'w:gz') as file:
                file.add(package, arcname=package.name, filter=portable_owner)
        else:
            archive = artifacts / (package.name+'.zip')
            with zipfile.ZipFile(archive, 'w', compression=zipfile.ZIP_DEFLATED) as file:
                for item in sorted(package.rglob('*')):
                    if item.is_file():
                        file.write(item, item.relative_to(package.parent))
        print(archive, flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--target', action='append', choices=SUPPORTED, required=True)
    parser.add_argument('--version', required=True)
    parser.add_argument('--out', type=pathlib.Path, default=ROOT/'artifacts')
    args = parser.parse_args()
    if not re.fullmatch(r'\d+\.\d+\.\d+',args.version):
        parser.error('Expected a numeric major.minor.patch version')
    sync_viewer()
    args.out.mkdir(parents=True,exist_ok=True)
    for target in args.target:
        build(target, args.version, args.out.resolve())
