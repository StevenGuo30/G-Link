#!/usr/bin/env python3
"""Bounded diagnostics, privacy and real engine integration; no system proxy changes."""
import http.server
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
DIST = Path(os.environ.get('GLINK_DIST_DIR', ROOT / 'dist'))


class Handler(http.server.BaseHTTPRequestHandler):
    followed = 0
    proxied = 0

    def do_GET(self):
        if self.path.startswith('http://probe.example.invalid/'):
            type(self).proxied += 1
        if self.path == '/slow':
            time.sleep(3)
        if self.path == '/never-follow':
            type(self).followed += 1
        if self.path == '/redirect':
            self.send_response(302)
            self.send_header('Location', '/never-follow')
            self.send_header('Content-Length', '0')
            self.end_headers()
            return
        if self.path == '/large':
            self.send_response(200)
            self.send_header('Transfer-Encoding', 'chunked')
            self.end_headers()
            try:
                for _ in range(100):
                    self.wfile.write(b'1000\r\n' + b'x' * 4096 + b'\r\n')
                self.wfile.write(b'0\r\n\r\n')
            except (BrokenPipeError, ConnectionResetError):
                pass
            return
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


servers = [http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler) for _ in range(2)]
for server in servers:
    threading.Thread(target=server.serve_forever, daemon=True).start()
try:
    with tempfile.TemporaryDirectory(prefix='glink-diagnostics-') as folder:
        temp = Path(folder)
        driver = temp / 'diagnostics'
        subprocess.run(['/usr/bin/xcrun', 'swiftc', '-swift-version', '5',
                        *[str(ROOT / 'gui/Sources' / name) for name in ['Core.swift', 'NodeSelection.swift', 'DiagnosticStore.swift', 'Diagnostics.swift']],
                        str(ROOT / 'gui/tests/DiagnosticsHarness.swift'), '-o', str(driver)], check=True, timeout=90)
        helper = temp / 'G-Link.app/Contents/Helpers/sing-box'
        helper.parent.mkdir(parents=True)
        shutil.copy2(DIST / 'G-Link.app/Contents/Helpers/sing-box', helper)
        with socket.socket() as sock:
            sock.bind(('127.0.0.1', 0))
            port = sock.getsockname()[1]
        subprocess.run([str(driver), str(temp / 'state'), *[str(s.server_port) for s in servers], str(helper), str(port)], check=True, timeout=60)
        assert Handler.followed == 0
        assert Handler.proxied > 0
finally:
    for server in servers:
        server.shutdown()
        server.server_close()
