#!/usr/bin/env python3
"""Synthetic localhost-only integrity test; no user app/config/node is read.

Usage: python3 Worker/self-test.py build/verified-worker/clash-speedtest[.exe]
On macOS the worker runs under sandbox-exec with outbound network restricted
solely to loopback. The in-memory HTTP CONNECT proxy additionally rejects all
non-fixture destinations. On Windows only the literal-loopback fixtures are
run; cases requiring a verified deny-network sandbox are explicitly skipped.
The configuration is passed only through stdin.
"""
import http.server
import json
import os
import select
import socket
import socketserver
import subprocess
import sys
import tempfile
import threading
import time
from pathlib import Path

SIZE = 64
SECRET = "fixture-private-credential-never-print"


class Target(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    redirected = 0
    mixed_gets = 0
    cold_heads = 0
    mixed_lock = threading.Lock()

    def log_message(self, *_):
        pass

    def handle(self):
        try:
            super().handle()
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            # A deliberately truncated/timeout fixture may close a keep-alive.
            pass

    def do_HEAD(self):
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "/forbidden-redirect")
        elif self.path == "/bad-head":
            self.send_response(503)
        elif self.path == "/cold-first-head":
            with type(self).mixed_lock:
                type(self).cold_heads += 1
                first_cold = type(self).cold_heads == 1
            if first_cold:
                time.sleep(0.14)
            self.send_response(200)
        elif self.path == "/hang-head":
            time.sleep(1.5)
            return
        else:
            if self.path == "/forbidden-redirect":
                type(self).redirected += 1
            self.send_response(200)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def do_GET(self):
        if self.path == "/redirect":
            self.send_response(302)
            self.send_header("Location", "/forbidden-redirect")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/forbidden-redirect":
            type(self).redirected += 1
        if self.path == "/bad-status":
            self.send_response(503)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if self.path == "/bad-range":
            self.send_response(206)
            self.send_header("Content-Range", f"bytes 1-{SIZE}/{SIZE + 1}")
        elif self.path == "/good-range":
            self.send_response(206)
            self.send_header("Content-Range", f"bytes 0-{SIZE - 1}/{SIZE}")
        elif self.path == "/slow-ttfb":
            time.sleep(0.16)
            self.send_response(200)
        else:
            self.send_response(200)
        if self.path == "/steady-ramp":
            length = 32760 + 32 * 65536
        else:
            length = SIZE + 1 if self.path == "/oversized" else SIZE
        if self.path != "/no-eof":
            self.send_header("Content-Length", str(length))
        self.end_headers()
        try:
            if self.path in ("/timeout", "/no-eof"):
                self.wfile.write(b"x" * (SIZE if self.path == "/no-eof" else 1))
                self.wfile.flush()
                time.sleep(1)
                self.close_connection = True
            elif self.path == "/steady-ramp":
                # Simulate TCP slow-start (~32 KiB/s during first 1.0s) followed by
                # steady ~1 MiB/s throughput so -max-duration steady-window discard is verified.
                for _ in range(10):
                    self.wfile.write(b"x" * 3276)
                    self.wfile.flush()
                    time.sleep(0.10)
                chunk = b"y" * 65536
                for _ in range(32):
                    self.wfile.write(chunk)
                    self.wfile.flush()
                    time.sleep(0.06)
            else:
                mixed_short = False
                if self.path == "/mixed":
                    with type(self).mixed_lock:
                        type(self).mixed_gets += 1
                        mixed_short = type(self).mixed_gets == 1
                body_len = length - 1 if self.path == "/truncated" or mixed_short else length
                self.wfile.write(b"x" * body_len)
                self.wfile.flush()
                if self.path == "/truncated" or mixed_short:
                    self.close_connection = True
        except (BrokenPipeError, ConnectionResetError):
            pass


class TargetServer(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True


class Proxy(socketserver.StreamRequestHandler):
    def handle(self):
        self.connection.settimeout(3)
        try:
            line = self.rfile.readline(8193).decode("ascii", "strict").strip()
            parts = line.split()
            if len(parts) != 3 or parts[0] != "CONNECT":
                return
            while True:
                header = self.rfile.readline(8193)
                if header in (b"\r\n", b"\n", b""):
                    break
                if len(header) > 8192:
                    return
            if parts[1] != f"127.0.0.1:{self.server.target_port}":
                return
            with socket.create_connection(("127.0.0.1", self.server.target_port), timeout=3) as remote:
                self.wfile.write(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                self.wfile.flush()
                peers = (self.connection, remote)
                while True:
                    ready, _, _ = select.select(peers, [], [], 3)
                    if not ready:
                        return
                    for src in ready:
                        chunk = src.recv(65536)
                        if not chunk:
                            return
                        (remote if src is self.connection else self.connection).sendall(chunk)
        except (OSError, UnicodeError, ValueError):
            return


class ProxyServer(socketserver.ThreadingTCPServer):
    daemon_threads = True
    allow_reuse_address = True


def sandbox_command(worker, *, deny_network=False):
    if sys.platform == "win32":
        if deny_network:
            raise RuntimeError("no verified Windows deny-network sandbox")
        return [str(worker)]
    if sys.platform != "darwin":
        raise RuntimeError("self-test requires macOS sandbox-exec or Windows loopback fixtures")
    if not os.path.exists("/usr/bin/sandbox-exec"):
        raise RuntimeError("sandbox-exec unavailable; refusing an unsandboxed self-test")
    profile = '''(version 1)
(allow default)
(deny file-write*)
(allow file-write* (literal "/dev/null"))
(deny network-outbound)
'''
    if not deny_network:
        profile += '(allow network-outbound (remote ip "localhost:*"))\n'
    return ["/usr/bin/sandbox-exec", "-p", profile, str(worker)]


def verify_network_denied(command, proxy_port):
    # Refuse to run unsafe fixture cases unless both TCP and UDP result in a
    # sandbox permission error, not merely a connection-refused result.
    probe = r'''
import errno, socket, sys

def denied(fn):
    try:
        fn()
    except OSError as e:
        if e.errno in (errno.EPERM, errno.EACCES):
            return
        raise
    raise RuntimeError("network deny canary failed")

with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
    denied(lambda: s.connect(("127.0.0.1", int(sys.argv[1]))))
with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
    denied(lambda: s.sendto(b"x", ("127.0.0.1", int(sys.argv[1]))))
'''
    result = subprocess.run(command[:-1] + [sys.executable, "-B", "-c", probe, str(proxy_port)],
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            env={"HOME": "/dev/null"}, timeout=10)
    if result.returncode != 0 or result.stdout or result.stderr:
        raise RuntimeError("TCP/UDP deny-network canary failed; refusing unsafe fixtures")


def run_case(command, proxy_port, target_port, path, *, name=r"\Asynthetic-node\z", config=None,
             config_arg="/dev/stdin", home=os.devnull):
    if config is None:
        config = ("proxies:\n"
                  "  - name: synthetic-node\n"
                  "    type: http\n"
                  "    server: 127.0.0.1\n"
                  f"    port: {proxy_port}\n"
                  "    username: synthetic-user\n"
                  f"    password: {SECRET}\n")
    args = command + ["-c", config_arg, "-f", name,
                      "-server-url", f"http://127.0.0.1:{target_port}{path}",
                      "-download-size", str(SIZE * 2), "-concurrent", "2",
                      "-timeout", "300ms", "-max-latency", "500ms",
                      "-rename=false", "-json-v1"]
    env = {key: home for key in ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA",
                                 "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME")}
    env.update({key: "synthetic-untrusted" for key in
                ("SAFE_PATHS", "SKIP_SAFE_PATH_CHECK", "SSL_CERT_FILE", "SSL_CERT_DIR")})
    if sys.platform == "win32":
        for key in ("SystemRoot", "WINDIR"):
            if key in os.environ:
                env[key] = os.environ[key]
    else:
        env["TMPDIR"] = "/dev/null"
    p = subprocess.run(args, input=config.encode(), stdout=subprocess.PIPE,
                       stderr=subprocess.PIPE, env=env, timeout=12)
    assert SECRET.encode() not in p.stdout + p.stderr
    assert b"127.0.0.1" not in p.stdout + p.stderr
    return p


def main():
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 Worker/self-test.py <worker>")
    worker = Path(sys.argv[1]).resolve(strict=True)
    if not worker.is_file() or not os.access(worker, os.X_OK):
        raise RuntimeError("worker is not an executable regular file")
    command = sandbox_command(worker)
    with tempfile.TemporaryDirectory(prefix="verified-worker-self-test-") as home, \
            TargetServer(("127.0.0.1", 0), Target) as target:
        with ProxyServer(("127.0.0.1", 0), Proxy) as proxy:
            proxy.target_port = target.server_address[1]
            for server in (target, proxy):
                threading.Thread(target=server.serve_forever, daemon=True).start()
            port = proxy.server_address[1]
            target_port = target.server_address[1]
            try:
                expected = {
                    "/good": (6, True, SIZE * 2),
                    "/cold-first-head": (6, True, SIZE * 2),
                    "/slow-ttfb": (6, True, SIZE * 2),
                    "/good-range": (6, True, SIZE * 2),
                    "/bad-head": (0, True, SIZE * 2),
                    "/redirect": (0, False, 0),
                    "/bad-status": (6, False, 0),
                    "/bad-range": (6, False, 0),
                    "/truncated": (6, False, (SIZE - 1) * 2),
                    "/mixed": (6, False, SIZE * 2 - 1),
                    "/oversized": (6, False, (SIZE + 1) * 2),
                    "/timeout": (6, False, 2),
                    "/no-eof": (6, False, SIZE * 2),
                }
                for config_arg in ("/dev/stdin", "-"):
                    for path, (heads, complete, received) in expected.items():
                        if path == "/mixed":
                            Target.mixed_gets = 0
                        if path == "/cold-first-head":
                            Target.cold_heads = 0
                        p = run_case(command, port, target_port, path, config_arg=config_arg, home=home)
                        assert p.returncode == 0, f"{path}: exit {p.returncode}"
                        assert p.stderr == b"", f"{path}: unexpected stderr"
                        assert p.stdout.endswith(b"\n") and p.stdout.count(b"\n") == 1
                        obj = json.loads(p.stdout)
                        assert set(obj) == {"version", "node_name", "node_type", "head_attempts", "head_successes",
                                            "latency_ms", "jitter_ms", "expected_bytes", "received_bytes",
                                            "download_complete", "download_bytes_per_second"}
                        assert obj["version"] == 1 and obj["node_name"] == "synthetic-node"
                        assert obj["head_attempts"] == 6 and obj["head_successes"] == heads, (path, obj)
                        assert obj["expected_bytes"] == SIZE * 2 and obj["received_bytes"] == received, (path, obj)
                        assert obj["download_complete"] is complete, (path, obj)
                        assert (obj["download_bytes_per_second"] > 0) == complete, (path, obj)
                        if path == "/cold-first-head":
                            assert obj["latency_ms"] < 60.0 and obj["jitter_ms"] < 30.0, (
                                f"cold first HEAD distorted steady latency/jitter: {obj}"
                            )
                        if path == "/slow-ttfb":
                            # 128 B body written instantly after 160 ms TTFB; body-only
                            # speed must vastly exceed 128 / 0.16 = 800 B/s.
                            assert obj["download_bytes_per_second"] > 5_000, (
                                f"TTFB delay polluted download throughput: {obj}"
                            )
                        print(f"PASS {config_arg} {path}")
                # Dead/blackholed node transport fail-fast: 2x500ms HEAD timeouts -> skip GET (<2.2s vs >3.3s)
                t0 = time.monotonic()
                p_dead = run_case(command, port, target_port, "/hang-head", home=home)
                dead_elapsed = time.monotonic() - t0
                assert p_dead.returncode == 0 and p_dead.stderr == b""
                dead_obj = json.loads(p_dead.stdout)
                assert dead_obj["head_attempts"] == 6 and dead_obj["head_successes"] == 0
                assert dead_obj["download_complete"] is False and dead_obj["received_bytes"] == 0
                assert dead_elapsed < 2.2, f"dead node did not fail-fast: {dead_elapsed:.2f}s"
                print(f"PASS /hang-head transport fail-fast ({dead_elapsed:.2f}s)")
                # Batch streaming mode (-batch-v1): single-process probe + speed + unsafe node isolation
                batch_cfg = (
                    "proxies:\n"
                    f"  - name: batch-good-1\n    type: http\n    server: 127.0.0.1\n    port: {port}\n    username: u\n    password: {SECRET}\n"
                    f"  - name: batch-good-2\n    type: http\n    server: 127.0.0.1\n    port: {port}\n    username: u\n    password: {SECRET}\n"
                    f"  - name: batch-unsafe-ssh\n    type: ssh\n    server: 127.0.0.1\n    port: {port}\n    username: u\n    password: {SECRET}\n"
                )
                probe_args = command + [
                    "-c", "-", "-batch-v1", "-batch-mode", "probe", "-batch-parallel", "4",
                    "-server-url", f"http://127.0.0.1:{target_port}/good",
                    "-max-latency", "500ms", "-rename=false",
                ]
                env_b = {key: home for key in ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA",
                                               "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME")}
                if sys.platform != "win32":
                    env_b["TMPDIR"] = "/dev/null"
                else:
                    for key in ("SystemRoot", "WINDIR"):
                        if key in os.environ:
                            env_b[key] = os.environ[key]
                pb = subprocess.run(probe_args, input=batch_cfg.encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env_b, timeout=12)
                assert pb.returncode == 0 and pb.stderr == b"", f"batch probe failed: {pb.returncode}"
                assert SECRET.encode() not in pb.stdout + pb.stderr and b"127.0.0.1" not in pb.stdout + pb.stderr
                probe_rows = {json.loads(ln)["node_name"]: json.loads(ln) for ln in pb.stdout.decode().splitlines() if ln.strip()}
                assert set(probe_rows) == {"batch-good-1", "batch-good-2", "batch-unsafe-ssh"}, probe_rows
                assert probe_rows["batch-good-1"]["alive"] is True and probe_rows["batch-good-1"]["head_successes"] == 3
                assert probe_rows["batch-unsafe-ssh"]["alive"] is False and probe_rows["batch-unsafe-ssh"]["node_type"] == "unsupported"
                speed_args = command + [
                    "-c", "-", "-batch-v1", "-batch-mode", "speed", "-batch-parallel", "2",
                    "-server-url", f"http://127.0.0.1:{target_port}/good",
                    "-download-size", str(SIZE * 2), "-concurrent", "2",
                    "-timeout", "300ms", "-max-latency", "500ms", "-rename=false",
                ]
                sb = subprocess.run(speed_args, input=batch_cfg.encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env_b, timeout=12)
                assert sb.returncode == 0 and sb.stderr == b"", f"batch speed failed: {sb.returncode}"
                assert SECRET.encode() not in sb.stdout + sb.stderr and b"127.0.0.1" not in sb.stdout + sb.stderr
                speed_rows = {json.loads(ln)["node_name"]: json.loads(ln) for ln in sb.stdout.decode().splitlines() if ln.strip()}
                assert speed_rows["batch-good-1"]["download_complete"] is True and speed_rows["batch-good-1"]["download_bytes_per_second"] > 0
                assert speed_rows["batch-unsafe-ssh"]["download_complete"] is False and speed_rows["batch-unsafe-ssh"]["node_type"] == "unsupported"
                assert speed_rows["batch-unsafe-ssh"].get("fail_reason") == "unsupported"
                # Steady-state time-boxed speed (-max-duration) discards 1.0s slow-start ramp & classifies http_blocked
                ramp_cfg = (
                    "proxies:\n"
                    f"  - name: ramp-node\n    type: http\n    server: 127.0.0.1\n    port: {port}\n    username: u\n    password: {SECRET}\n"
                )
                ramp_args = command + [
                    "-c", "-", "-batch-v1", "-batch-mode", "speed", "-batch-parallel", "1",
                    "-server-url", f"http://127.0.0.1:{target_port}/steady-ramp",
                    "-download-size", str(16 * 1024 * 1024), "-concurrent", "1",
                    "-timeout", "2s", "-max-latency", "500ms", "-max-duration", "2400ms", "-rename=false",
                ]
                rb = subprocess.run(ramp_args, input=ramp_cfg.encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env_b, timeout=15)
                assert rb.returncode == 0 and rb.stderr == b"", f"batch steady-ramp failed: {rb.returncode}"
                ramp_obj = json.loads(rb.stdout.decode().strip())
                assert ramp_obj["download_complete"] is True and ramp_obj["time_capped"] is True, ramp_obj
                # Average including 1s slow-start would be ~550 KiB/s; steady-state after 1s discard must exceed 800 KiB/s.
                assert ramp_obj["download_bytes_per_second"] > 800_000, f"steady warmup not discarded: {ramp_obj}"
                blocked_args = command + [
                    "-c", "-", "-batch-v1", "-batch-mode", "speed", "-batch-parallel", "1",
                    "-server-url", f"http://127.0.0.1:{target_port}/bad-status",
                    "-download-size", str(SIZE * 2), "-concurrent", "1",
                    "-timeout", "500ms", "-max-latency", "500ms", "-rename=false",
                ]
                bb = subprocess.run(blocked_args, input=ramp_cfg.encode(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env_b, timeout=10)
                assert bb.returncode == 0
                blocked_obj = json.loads(bb.stdout.decode().strip())
                assert blocked_obj["download_complete"] is False and blocked_obj.get("fail_reason") == "http_blocked", blocked_obj
                print("PASS -batch-v1 probe, speed, steady-window, fail_reason, and unsafe-node isolation")
                assert Target.redirected == 0, "a redirect was followed"
                for regex, config in ((r"\Amissing\z", None), ("[", None),
                                      (r"\Asynthetic-node\z", "not: [valid\n" + SECRET)):
                    p = run_case(command, port, target_port, "/good", name=regex, config=config, home=home)
                    assert p.returncode != 0 and p.stdout == b"" and p.stderr == b""
                print("PASS empty selection, invalid regex, and invalid config")
                node = ("proxies:\n  - name: synthetic-node\n    type: http\n"
                        "    server: 127.0.0.1\n    port: {}\n"
                        "    username: synthetic-user\n    password: " + SECRET + "\n")
                for invalid in ("-1", "0", "65536", "1.5", '"-1"', "null"):
                    p = run_case(command, port, target_port, "/good", config=node.format(invalid), home=home)
                    assert p.returncode != 0 and p.stdout == b"" and p.stderr == b"", invalid
                p = run_case(command, port, target_port, "/good", config=node.format(f'"{port}"'), home=home)
                assert p.returncode != 0 and p.stdout == b"" and p.stderr == b""
                print("PASS invalid node ports, including quoted integers")
                p = run_case(command, port, target_port, "/good", config_arg="not-stdin", home=home)
                assert p.returncode != 0 and p.stdout == b"" and p.stderr == b""
                print("PASS filesystem configuration path rejected")
                assert not list(Path(home).iterdir()), "worker wrote to inherited home/config path"
                print("PASS no writes to inherited home/config paths")
                if sys.platform == "win32":
                    print("SKIP deny-network unsafe-node fixtures: no verified Windows sandbox")
                    return
                deny_command = sandbox_command(worker, deny_network=True)
                verify_network_denied(deny_command, port)
                common = {"name": "synthetic-node", "server": "127.0.0.1", "port": port}
                http = dict(common, type="http")
                unsafe = [
                    dict(common, type="ssh", username="synthetic-user", password=SECRET),
                    dict(common, type="wireguard", workers=2),
                    dict(http, headers={"X\r\nInjected": "x"}),
                    dict(http, HEADERS={"X": "x\r\nInjected: y"}),
                    dict(http, **{"headerſ": {"X": "x"}}),
                    dict(http, headers={}),
                    dict(http, headers=None),
                ]
                for item in unsafe:
                    config = json.dumps({"proxies": [item]})
                    p = run_case(deny_command, port, target_port, "/good", config=config)
                    assert p.returncode != 0 and p.stdout == b"" and p.stderr == b""
                print("PASS deny-network SSH, WireGuard, and custom HTTP header rejection")
            finally:
                proxy.shutdown()
                target.shutdown()


if __name__ == "__main__":
    main()
