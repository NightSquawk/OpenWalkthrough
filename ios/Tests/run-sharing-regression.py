#!/usr/bin/env python3
"""Exercise the Swift client against isolated loopback servers with generated data."""
import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import socket
import subprocess
import tempfile
import time
from urllib.request import Request, urlopen
from threading import Thread


@contextmanager
def integration_server(binary, directory, token):
    if binary is None:
        yield None
        return
    with socket.socket() as port:
        port.bind(('127.0.0.1', 0))
        address = '127.0.0.1:' + str(port.getsockname()[1])
    origin = 'http://' + address
    with subprocess.Popen([binary, 'serve', '-listen', address, '-data', str(directory / 'library'), '-web', ''],
                          env={**os.environ, 'WALKTHROUGH_TOKEN': token}, stdout=subprocess.DEVNULL,
                          stderr=subprocess.DEVNULL) as process:
        try:
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise RuntimeError('test server exited before accepting connections')
                try:
                    with socket.create_connection(('127.0.0.1', int(address.split(':')[1])), timeout=.2):
                        break
                except OSError:
                    time.sleep(.05)
            yield origin
        finally:
            process.terminate()
            process.wait(timeout=10)


def verify_backend(origin, token, expected):
    def get(path):
        request = Request(origin + '/api/v1/scans' + path, headers={'Authorization': 'Bearer ' + token})
        with urlopen(request, timeout=10) as response:
            return response.read()
    entries = json.loads(get(''))['scans']
    assert len(entries) == 1 and entries[0]['title'] == 'Synthetic scan'
    scan = entries[0]
    assert {f['name']: f['size'] for f in scan['files']} == {k: len(v) for k, v in expected.items()}
    for name, data in expected.items():
        assert get('/' + scan['id'] + '/files/' + name) == data
    print('PASS Go library create, upload, repeat, list and download with exact synthetic bytes')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--server-binary', type=Path, help='also exercise an isolated OpenWalkthrough server executable')
    args = parser.parse_args()
    expected = {'floor-plan.pdf': b'%PDF-synthetic', 'room.glb': b'G' * (3 * 1024 * 1024),
                'notes.txt': b'First note\n\nSecond note\n'}
    project = Path(__file__).resolve().parents[1]
    token = secrets.token_hex(16)
    received = {}
    creates = []
    redirect_targets = []
    writes = []

    class Library(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def reply(self, code, value):
            data = json.dumps(value).encode()
            self.send_response(code)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def authorized(self):
            if self.headers.get('Authorization') == 'Bearer ' + token:
                return True
            self.reply(401, {})
            return False

        def manifest(self):
            return dict(id=creates[0], title='Synthetic scan', files=[dict(name=k, size=len(v)) for k, v in received.items()])

        def do_GET(self):
            if self.path == '/redirect-target':
                redirect_targets.append(self.path)
                self.reply(200, {})
            elif not self.authorized():
                return
            elif self.path == '/api/v1/scans':
                self.reply(200, {'scans': []})
            elif creates and self.path == '/api/v1/scans/' + creates[0]:
                self.reply(200, self.manifest())
            else:
                self.reply(404, {})

        def do_POST(self):
            if not self.authorized():
                return
            item = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            assert self.path == '/api/v1/scans' and set(item) == {'title', 'id'} and item['title'] == 'Synthetic scan'
            creates.append(item['id'])
            self.reply(201 if len(creates) == 1 else 200, self.manifest())

        def do_PUT(self):
            if self.path == '/redirect-target':
                redirect_targets.append(self.path)
                self.reply(200, {})
                return
            if not self.authorized():
                return
            prefix = '/api/v1/scans/' + creates[0] + '/files/'
            assert self.path.startswith(prefix)
            name = self.path[len(prefix):]
            size = int(self.headers['Content-Length'])
            data = self.rfile.read(size)
            if name == 'room.glb' and name not in writes:
                writes.append(name)
                self.reply(503, {})
                return
            writes.append(name)
            received[name] = data
            self.reply(201, dict(name=name, size=len(data)))

    class Redirect(Library):
        def do_POST(self):
            if self.authorized():
                item = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
                self.reply(201, dict(**item, files=[]))

        def do_PUT(self):
            self.rfile.read(int(self.headers['Content-Length']))
            self.do_GET()

        def do_GET(self):
            if self.authorized():
                self.send_response(307)
                self.send_header('Location', origin + '/redirect-target')
                self.end_headers()

    with tempfile.TemporaryDirectory() as build:
        binary = Path(build) / 'sharing-test'
        sources = ['Sources/RefuseHTTPRedirects.swift', 'Sources/SharedScanClient.swift',
                   'Sources/SharedUploadDraft.swift', 'Tests/SharedScanRegression.swift']
        subprocess.run(['xcrun', 'swiftc', *sources, '-o', binary], cwd=project, check=True)
        with ThreadingHTTPServer(('127.0.0.1', 0), Library) as library, ThreadingHTTPServer(('127.0.0.1', 0), Redirect) as redirect:
            origin = 'http://127.0.0.1:' + str(library.server_port)
            for server in [library, redirect]:
                Thread(target=server.serve_forever, daemon=True).start()
            try:
                server_binary = args.server_binary.resolve() if args.server_binary else None
                with integration_server(server_binary, Path(build), token) as server_origin:
                    env = {**os.environ, 'OW_TEST_TOKEN': token, 'OW_TEST_ORIGIN': origin,
                           'OW_REDIRECT_ORIGIN': 'http://127.0.0.1:' + str(redirect.server_port)}
                    env.pop('OW_INTEGRATION_ORIGIN', None)
                    if server_origin:
                        env['OW_INTEGRATION_ORIGIN'] = server_origin
                    subprocess.run([binary], timeout=90, check=True, env=env)
                    if server_origin:
                        verify_backend(server_origin, token, expected)
            finally:
                library.shutdown()
                redirect.shutdown()
    assert not redirect_targets and len(creates) == 2 and len(set(creates)) == 1
    assert received == expected
    print('PASS synthetic loopback server verified exact upload bytes and retry ID')


if __name__ == '__main__':
    main()
