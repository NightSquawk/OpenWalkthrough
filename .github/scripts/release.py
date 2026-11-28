#!/usr/bin/env python3
"""Select a main-reachable version or publish verified binaries using GitHub REST."""

import argparse
import dataclasses
import hashlib
import json
import os
import re
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

API = 'https://api.github.com'
UPLOADS = 'https://uploads.github.com'
VERSION = re.compile(r'v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\Z', re.ASCII)
SHA = re.compile(r'[0-9a-f]{40}\Z', re.ASCII)
REPO = re.compile(r'[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*\Z', re.ASCII)
NAME = re.compile(r'[A-Za-z0-9][A-Za-z0-9._-]{0,200}\Z', re.ASCII)
SUMS = 'SHA256SUMS.txt'
MARKER = '<!-- openwalkthrough-source: '


class ReleaseError(Exception):
    pass


class APIError(ReleaseError):
    def __init__(self, method, address, status):
        self.status = status
        super().__init__(f'{method} {urllib.parse.urlsplit(address).path} returned HTTP {status}')


class DownloadRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if req.get_method() != 'GET' or urllib.parse.urlsplit(newurl).scheme != 'https':
            raise ReleaseError('Unexpected redirect from GitHub')
        result = super().redirect_request(req, fp, code, msg, headers, newurl)
        if result:
            result.remove_header('Authorization')
        return result


class GitHub:
    def __init__(self, token=''):
        self.token = token
        self.opener = urllib.request.build_opener(DownloadRedirect())

    def request(self, method, path, *, body=None, asset=None, download=False):
        url = (UPLOADS if asset else API) + path
        headers = {'Accept': 'application/octet-stream' if download else 'application/vnd.github+json',
                   'User-Agent': 'OpenWalkthrough-release', 'X-GitHub-Api-Version': '2022-11-28'}
        data = None
        if asset:
            data = asset.path.open('rb')
            headers.update({'Content-Type': 'application/octet-stream', 'Content-Length': str(asset.size)})
        elif body is not None:
            data = json.dumps(body, separators=(',', ':')).encode()
            headers['Content-Type'] = 'application/json'
        try:
            req = urllib.request.Request(url, data=data, method=method, headers=headers)
            if self.token:
                req.add_unredirected_header('Authorization', 'Bearer ' + self.token)
            with self.opener.open(req, timeout=120) as response:
                if download:
                    return hashlib.file_digest(response, 'sha256').hexdigest()
                raw = response.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as error:
            error.close()
            raise APIError(method, url, error.code) from None
        finally:
            if asset:
                data.close()

    def pages(self, path):
        for page in range(1, 10001):
            rows = self.request('GET', f'{path}?per_page=100&page={page}')
            if not isinstance(rows, list):
                raise ReleaseError(f'Expected a paginated list at {path}')
            yield from rows
            if len(rows) < 100:
                return
        raise ReleaseError('GitHub pagination exceeded the supported limit')


def repository(value):
    if not REPO.fullmatch(value or ''):
        raise ReleaseError('Expected a GitHub owner/repository')
    return value


def version(value):
    if not VERSION.fullmatch(value or ''):
        raise ReleaseError('Expected a vMAJOR.MINOR.PATCH tag without leading zeros')
    return value


def checked_sha(value):
    if not SHA.fullmatch(value or ''):
        raise ReleaseError('Expected a full lowercase commit SHA')
    return value


def commit_at(api, source, ref):
    path = f'/repos/{source}/git/ref/{ref}'
    obj = api.request('GET', path)['object']
    seen = set()
    while obj.get('type') == 'tag':
        sha = checked_sha(obj['sha'])
        if sha in seen or len(seen) >= 16:
            raise ReleaseError('Invalid nested annotated tag')
        seen.add(sha)
        obj = api.request('GET', f'/repos/{source}/git/tags/{sha}')['object']
    if obj.get('type') != 'commit':
        raise ReleaseError(f'{ref} does not reference a commit')
    return checked_sha(obj['sha'])


def is_on_main(api, source, sha, main):
    if sha == main:
        return True
    comparison = api.request('GET', f'/repos/{source}/compare/{sha}...{main}?per_page=1')
    return comparison['status'] in ('ahead', 'identical') and comparison['merge_base_commit']['sha'] == sha


def source_record(source, tag, sha):
    return {'repository': source, 'tag': tag, 'sha': sha}


def release_body(source, tag, sha):
    record = json.dumps(source_record(source, tag, sha), separators=(',', ':'), sort_keys=True)
    return f'Built from [{source} at {tag}](https://github.com/{source}/commit/{sha}).\n\n{MARKER}{record} -->'


def verify_source(release, source, tag, sha):
    markers = [line for line in (release.get('body') or '').splitlines() if line.startswith(MARKER)]
    expected = source_record(source, tag, sha)
    try:
        if len(markers) == 1 and markers[0].endswith(' -->'):
            actual = json.loads(markers[0][len(MARKER):-4])
            if release.get('tag_name') == tag and actual == expected:
                return
    except ValueError:
        pass
    raise ReleaseError(f'{tag} already has a release for a different or unverified source; refusing to change it')


def releases_for(api, dest):
    by_tag = {}
    for r in api.pages(f'/repos/{dest}/releases'):
        tag = r['tag_name']
        if VERSION.fullmatch(tag):
            if tag in by_tag:
                raise ReleaseError(f'Multiple releases for {tag}')
            by_tag[tag] = r
    return by_tag


def verify_receipt_tag(api, dest, tag, receipt_sha):
    if receipt_sha != commit_at(api, dest, 'tags/' + tag):
        raise ReleaseError(f'{dest} release tag {tag} moved from its original commit')


def select(api, source, dest, requested):
    releases = releases_for(api, dest)
    if requested:
        tags = [version(requested)]
    else:
        tags = {item['name'] for item in api.pages(f'/repos/{source}/tags') if VERSION.fullmatch(item['name'])}
        tags = sorted(tags, key=lambda t: tuple(map(int, VERSION.fullmatch(t).groups())))
    main = commit_at(api, source, 'heads/main') if tags else None
    for tag in tags:
        sha = commit_at(api, source, 'tags/' + tag)
        existing = releases.get(tag)
        if existing:
            verify_source(existing, source, tag, sha)
            if not existing['draft']:
                if dest.lower() == source.lower():
                    verify_receipt_tag(api, dest, tag, sha)
                else:
                    verify_receipt_tag(api, dest, tag, checked_sha(existing['target_commitish']))
        if not is_on_main(api, source, sha, main):
            if requested or existing:
                raise ReleaseError(f'{tag} does not point to a commit reachable from main')
            continue
        if existing and not existing['draft']:
            if requested:
                return {'ready': 'false', 'repository': source, 'tag': tag, 'version': tag[1:], 'sha': sha}
            continue
        return {'ready': 'true', 'repository': source, 'tag': tag, 'version': tag[1:], 'sha': sha}
    return {'ready': 'false', 'repository': source, 'tag': '', 'version': '', 'sha': ''}


@dataclasses.dataclass(frozen=True)
class Artifact:
    path: Path
    size: int
    sha: str

    @classmethod
    def inspect(cls, path):
        with path.open('rb') as stream:
            return cls(path, os.fstat(stream.fileno()).st_size, hashlib.file_digest(stream, 'sha256').hexdigest())


def artifacts(directory, scratch):
    if directory.is_symlink() or not directory.is_dir():
        raise ReleaseError('A directory of build products is required')
    files = {}
    names = set()
    received_sums = None
    for path in sorted(directory.rglob('*')):
        if path.is_symlink():
            raise ReleaseError('Symbolic links are not release assets')
        if path.is_dir():
            continue
        if not path.is_file() or not NAME.fullmatch(path.name) or path.name.endswith('.'):
            raise ReleaseError(f'Unsupported asset name: {path.name!r}')
        if path.name.casefold() in names:
            raise ReleaseError(f'Duplicate asset name: {path.name}')
        names.add(path.name.casefold())
        if path.name == SUMS:
            received_sums = path
        elif path.name.casefold() == SUMS.casefold():
            raise ReleaseError(f'Reserved asset name: {path.name}')
        else:
            files[path.name] = Artifact.inspect(path)
    if not files:
        raise ReleaseError('No build products to publish')
    generated = scratch / SUMS
    generated.write_bytes(''.join(f'{files[name].sha}  {name}\n' for name in sorted(files)).encode('ascii'))
    sums_asset = Artifact.inspect(generated)
    if received_sums and Artifact.inspect(received_sums).sha != sums_asset.sha:
        raise ReleaseError('Supplied SHA256SUMS.txt does not match the build products')
    files[SUMS] = sums_asset
    return files


def verify_asset(api, dest, expected, remote):
    if remote.get('state') != 'uploaded' or remote['size'] != expected.size:
        raise ReleaseError(f'Published asset {remote["name"]} has a different size or state')
    digest = remote.get('digest')
    if digest is None:
        actual = api.request('GET', f'/repos/{dest}/releases/assets/{int(remote["id"])}', download=True)
    else:
        actual = digest.removeprefix('sha256:') if digest.startswith('sha256:') else ''
    if expected.sha != actual:
        raise ReleaseError(f'Published asset {remote["name"]} has a different SHA-256')


def inventory(api, dest, release, files):
    by_name = {}
    for a in api.pages(f'/repos/{dest}/releases/{int(release["id"])}/assets'):
        name = a['name']
        if name in by_name or name not in files:
            raise ReleaseError(f'Unexpected release asset: {name!r}')
        by_name[name] = a
        # GitHub can retain a zero-byte "starter" after a failed asset upload.
        # Only that unpublished placeholder can be cleared on a retry.
        if not (release['draft'] and a.get('state') == 'starter' and a['size'] == 0):
            verify_asset(api, dest, files[name], a)
    return by_name


def ensure_source(api, source, tag, sha):
    if commit_at(api, source, 'tags/' + tag) != sha or not is_on_main(api, source, sha, commit_at(api, source, 'heads/main')):
        raise ReleaseError('The selected tag moved or is no longer reachable from main')


def ensure_dest_tag(api, dest, tag, target, required=False):
    try:
        verify_receipt_tag(api, dest, tag, target)
    except APIError as err:
        if required or err.status != 404:
            raise


def publish(api, source, dest, tag, sha, files, workflow_sha=''):
    ensure_source(api, source, tag, sha)
    path = f'/repos/{dest}/releases'
    release = releases_for(api, dest).get(tag)
    if release:
        verify_source(release, source, tag, sha)
    if dest.lower() == source.lower():
        target = sha
    elif release:
        target = checked_sha(release['target_commitish'])
    else:
        target = checked_sha(workflow_sha) if workflow_sha else commit_at(api, dest, 'heads/main')
    ensure_dest_tag(api, dest, tag, target, required=bool(release and not release['draft']))
    if not release:
        release = api.request('POST', path, body={'tag_name': tag, 'target_commitish': target,
                              'name': f'OpenWalkthrough {tag}', 'body': release_body(source, tag, sha), 'draft': True})
    remote = inventory(api, dest, release, files)
    if not release['draft']:
        if remote.keys() != files.keys():
            raise ReleaseError('Published release is missing build products')
        return
    for name, item in files.items():
        previous = remote.get(name)
        if previous and previous['state'] == 'uploaded':
            continue
        if previous:
            api.request('DELETE', f'{path}/assets/{int(previous["id"])}')
        upload = f'{path}/{int(release["id"])}/assets?name={urllib.parse.quote(name, safe="")}'
        created = api.request('POST', upload, asset=item)
        if created['name'] != name:
            raise ReleaseError(f'GitHub renamed {name} to {created["name"]}')
        verify_asset(api, dest, item, created)
    # Re-read all assets before making the release visible. If the request is
    # interrupted, a subsequent invocation can resume the source-bound draft.
    current = api.request('GET', f'{path}/{int(release["id"])}')
    verify_source(current, source, tag, sha)
    if current['target_commitish'] != target:
        raise ReleaseError('Destination target changed during upload; draft retained')
    seen = inventory(api, dest, current, files)
    if seen.keys() != files.keys() or any(a['state'] != 'uploaded' for a in seen.values()):
        raise ReleaseError('Upload verification incomplete; release kept as draft')
    ensure_source(api, source, tag, sha)
    ensure_dest_tag(api, dest, tag, target)
    if current['draft']:
        released = api.request('PATCH', f'{path}/{int(release["id"])}', body={'draft': False})
        verify_source(released, source, tag, sha)
        if released['draft']:
            raise ReleaseError('GitHub did not publish the verified draft')
    ensure_dest_tag(api, dest, tag, target, required=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest='action', required=True)
    sub.add_parser('select')
    sub.add_parser('publish').add_argument('artifacts', type=Path)
    args = parser.parse_args()
    dest = repository(os.environ.get('GITHUB_REPOSITORY'))
    source = repository(os.environ.get('OW_SOURCE_REPOSITORY') or dest)
    token = os.environ.get('GITHUB_TOKEN', '')
    api = GitHub(token)
    tag = os.environ.get('OW_TAG', '')
    if args.action == 'select':
        result = select(api, source, dest, tag)
        lines = ''.join(f'{key}={value}\n' for key, value in result.items())
        if output := os.environ.get('GITHUB_OUTPUT'):
            with open(output, 'a', encoding='utf-8') as stream:
                stream.write(lines)
        sys.stdout.write(lines)
    else:
        if not token:
            raise ReleaseError('GITHUB_TOKEN is required to publish release assets')
        with tempfile.TemporaryDirectory() as tmp:
            publish(api, source, dest, version(tag), checked_sha(os.environ.get('OW_SHA')), artifacts(args.artifacts, Path(tmp)), os.environ.get('GITHUB_SHA', ''))
        print(f'Verified release {dest} {tag}')


if __name__ == '__main__':
    try:
        main()
    except (ReleaseError, OSError, ValueError, KeyError) as error:
        sys.exit(str(error))
