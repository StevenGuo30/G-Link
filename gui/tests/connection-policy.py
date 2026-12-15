#!/usr/bin/env python3
"""Real engine switching and streaming against localhost, without system proxy changes."""
import json
import os
from pathlib import Path
import select
import shutil
import socket
import socketserver
import struct
import subprocess
import tempfile
import threading
import time
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
DIST = Path(os.environ.get("GLINK_DIST_DIR", ROOT / "dist"))
delays = {"a": 0.02, "b": 0.35}
failures = set()
upstreams = {}


def exact(sock, count):
    data = b""
    while len(data) < count:
        chunk = sock.recv(count - len(data))
        if not chunk:
            raise EOFError()
        data += chunk
    return data


class Server(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True

    def handle_error(self, *args):
        pass


class Socks(socketserver.BaseRequestHandler):
    def handle(self):
        upstream = None
        try:
            sock = self.request
            sock.settimeout(10)
            if self.server.label in failures:
                return
            _, count = exact(sock, 2)
            exact(sock, count)
            sock.sendall(b"\x05\x00")
            version, command, _, kind = exact(sock, 4)
            assert version == 5 and command == 1
            host = socket.inet_ntoa(exact(sock, 4)) if kind == 1 else exact(sock, exact(sock, 1)[0]).decode()
            port = struct.unpack("!H", exact(sock, 2))[0]
            assert host == "127.0.0.1", "Fixture must never access the internet"
            time.sleep(delays[self.server.label])
            upstream = socket.create_connection((host, port), timeout=4)
            upstreams[upstream.getsockname()] = self.server.label
            sock.sendall(b"\x05\x00\x00\x01" + socket.inet_aton("127.0.0.1") + b"\x00\x00")
            while True:
                ready, _, _ = select.select([sock, upstream], [], [], 5)
                if not ready:
                    return
                for source in ready:
                    data = source.recv(65536)
                    if not data:
                        return
                    (upstream if source is sock else sock).sendall(data)
        except (OSError, EOFError):
            pass
        finally:
            if upstream:
                upstream.close()


class HTTP(socketserver.BaseRequestHandler):
    def handle(self):
        try:
            sock = self.request
            request = b""
            while b"\r\n\r\n" not in request:
                chunk = sock.recv(4096)
                if not chunk:
                    return
                request += chunk
            if b"/which " in request:
                label = upstreams.get(self.client_address, "?").encode()
                sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 1\r\nConnection: close\r\n\r\n" + label)
                return
            if b"/stream " not in request:
                sock.sendall(b"HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n")
                return
            sock.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 8192000\r\nConnection: close\r\n\r\n")
            for _ in range(2000):
                sock.sendall(b"x" * 4096)
                time.sleep(0.02)
        except OSError:
            pass


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def main():
    servers = []
    try:
        for label, handler in [("a", Socks), ("b", Socks), ("http", HTTP)]:
            server = Server(("127.0.0.1", 0), handler)
            server.label = label
            servers.append(server)
            threading.Thread(target=server.serve_forever, daemon=True).start()
        with tempfile.TemporaryDirectory(prefix="glink-connection-policy-") as temp:
            root = Path(temp)
            state = root / "state"
            state.mkdir()
            driver = root / "policy-harness"
            subprocess.run(["/usr/bin/xcrun", "swiftc", "-swift-version", "5", ROOT / "gui/Sources/Core.swift", ROOT / "gui/Sources/NodeSelection.swift",
                            ROOT / "gui/Sources/Diagnostics.swift", ROOT / "gui/Sources/DiagnosticStore.swift",
                            ROOT / "gui/tests/ConnectionPolicyHarness.swift", "-o", driver], check=True, timeout=60)
            helper = root / "G-Link.app/Contents/Helpers/sing-box"
            helper.parent.mkdir(parents=True)
            shutil.copy2(DIST / "G-Link.app/Contents/Helpers/sing-box", helper)
            mixed, http_port = free_port(), servers[2].server_address[1]
            source = {
                "inbounds": [{"type": "mixed", "listen": "127.0.0.1", "listen_port": mixed}],
                "outbounds": [{"type": "socks", "tag": label, "server": "127.0.0.1", "server_port": server.server_address[1]}
                              for label, server in zip(["a", "b"], servers[:2])] + [
                    {"type": "urltest", "tag": "auto", "outbounds": ["a", "b"],
                     "url": f"http://127.0.0.1:{http_port}/probe", "interval": "30s", "idle_timeout": "1m",
                     "tolerance": 80, "interrupt_exist_connections": True},
                    {"type": "selector", "tag": "select", "outbounds": ["auto", "b"], "default": "auto", "interrupt_exist_connections": True}],
                "route": {"final": "select"},
            }
            (state / "config.json").write_text(json.dumps(source))
            subprocess.run([driver, state, helper, str(http_port)], check=True, timeout=50)
            prepared = json.loads((state / "engine-runtime.json").read_text())
            assert prepared["outbounds"][2]["interval"] == "3m"
            assert prepared["outbounds"][2]["idle_timeout"] == "3m"
            # Only accelerate time in a disposable copy after checking the real
            # production runtime. Keep the actual tolerance and nesting intact.
            prepared["outbounds"][2]["interval"] = "1s"
            api_config = prepared["experimental"]["clash_api"]
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))

            def api(path, data=None):
                request = urllib.request.Request("http://" + api_config["external_controller"] + path,
                    data=json.dumps(data).encode() if data else None,
                    headers={"Authorization": "Bearer " + api_config["secret"], "Content-Type": "application/json"},
                    method="PUT" if data else "GET")
                with opener.open(request, timeout=2) as response:
                    return json.load(response) if response.status == 200 else None

            def wait_node(expected):
                deadline = time.monotonic() + 8
                while time.monotonic() < deadline:
                    try:
                        if api("/proxies/auto")["now"] == expected:
                            return
                    except OSError:
                        pass
                    time.sleep(0.1)
                raise AssertionError("Node selection did not reach " + expected)

            def stream():
                client = socket.create_connection(("127.0.0.1", mixed), timeout=2)
                client.sendall(f"CONNECT 127.0.0.1:{http_port} HTTP/1.1\r\nHost: localhost\r\n\r\n".encode())
                header = b""
                while b"\r\n\r\n" not in header:
                    header += exact(client, 1)
                assert b"200" in header
                client.sendall(b"GET /stream HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
                assert client.recv(8192)
                return client

            def observe(client, duration):
                count, closed, deadline = 0, False, time.monotonic() + duration
                while time.monotonic() < deadline:
                    if select.select([client], [], [], 0.1)[0]:
                        try:
                            data = client.recv(65536)
                        except ConnectionResetError:
                            data = b""
                        if not data:
                            closed = True
                            break
                        count += len(data)
                return count, closed

            for legacy in (True, False):
                delays.update(a=0.02, b=0.35)
                failures.clear()
                for group in prepared["outbounds"][2:]:
                    group["interrupt_exist_connections"] = legacy
                config = root / "switch-fixture.json"
                config.write_text(json.dumps(prepared))
                with (root / "engine.log").open("wb") as log:
                    process = subprocess.Popen([helper, "run", "-c", config], stdout=log, stderr=log)
                    clients = []
                    try:
                        wait_node("a")
                        client = stream()
                        clients.append(client)
                        if not legacy:
                            delays.update(a=0.12, b=0.02)
                            count, closed = observe(client, 3)
                            assert count > 0 and not closed and api("/proxies/auto")["now"] == "a"
                            print("PASS: 轻微延迟优势不切换，已有下载持续传输", flush=True)
                        delays.update(a=0.35, b=0.02)
                        wait_node("b")
                        count, closed = observe(client, 1.5)
                        assert closed == legacy and (legacy or count > 0)
                        print("PASS: " + ("旧策略能复现切换中断" if legacy else "自动切换后原下载继续"), flush=True)
                        if not legacy:
                            new_client = stream()
                            clients.append(new_client)
                            chains = [item["chains"] for item in api("/connections")["connections"]]
                            assert any("a" in chain for chain in chains) and any("b" in chain for chain in chains)
                            failures.add("b")
                            wait_node("a")
                            count, closed = observe(client, 1)
                            assert count > 0 and not closed
                            print("PASS: 新连接走新节点；节点检测失败后仍能选回可用节点", flush=True)
                            failures.clear()
                            api("/proxies/select", {"name": "b"})
                            count, closed = observe(client, 1)
                            assert count > 0 and not closed
                            print("PASS: 外层选择组切换也保留已有连接", flush=True)
                    finally:
                        for client in clients:
                            client.close()
                        process.terminate()
                        try:
                            process.wait(timeout=3)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait()
    finally:
        for server in servers:
            server.shutdown()
            server.server_close()


if __name__ == "__main__":
    main()
