#!/usr/bin/env python3
"""Synthetic auth-rejection/recovery acceptance against official tursodb 0.8.2.

All listeners bind to IPv4 loopback. This test does not contact Turso Cloud,
download software, or use a real credential.
"""

import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def free_port(used):
    while True:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        if port not in used:
            used.add(port)
            return port


def wait_for_server(port, process):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError("local tursodb server exited before listening")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError("local tursodb server did not listen on IPv4 loopback")


def stop(process):
    if process is None or process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)


def main():
    binary_value = os.environ.get("TURSODB_BIN")
    if not binary_value:
        raise SystemExit("Set TURSODB_BIN to an already-installed official tursodb 0.8.2 binary.")
    binary = Path(binary_value).expanduser().resolve()
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise SystemExit("TURSODB_BIN is not an executable file.")
    version = subprocess.run(
        [str(binary), "--version"], capture_output=True, text=True, timeout=10
    ).stdout.strip()
    if "0.8.2" not in version:
        raise SystemExit("Expected official tursodb 0.8.2.")
    mix = shutil.which("mix")
    if not mix:
        raise SystemExit("mix is not on PATH.")

    used = set()
    server_port = free_port(used)
    proxy_port = free_port(used)
    with tempfile.TemporaryDirectory(prefix="turso-ex-auth-recovery-") as temporary:
        work = Path(temporary)
        server_log = work / "server.log"
        proxy_log = work / "proxy.log"
        ready_file = work / "proxy.ready"
        stats_file = work / "proxy-stats.json"
        server_output = server_log.open("w")
        proxy_output = proxy_log.open("w")
        server = None
        proxy = None
        try:
            server = subprocess.Popen(
                [str(binary), str(work / "server.db"), "--sync-server", f"127.0.0.1:{server_port}"],
                cwd=work,
                stdout=server_output,
                stderr=subprocess.STDOUT,
            )
            wait_for_server(server_port, server)
            proxy = subprocess.Popen(
                [
                    sys.executable,
                    str(ROOT / "scripts/local_sync_auth_proxy.py"),
                    "--listen-port",
                    str(proxy_port),
                    "--upstream-port",
                    str(server_port),
                    "--ready-file",
                    str(ready_file),
                    "--stats-file",
                    str(stats_file),
                ],
                cwd=ROOT,
                stdout=proxy_output,
                stderr=subprocess.STDOUT,
            )
            deadline = time.monotonic() + 10
            while not ready_file.exists() and time.monotonic() < deadline:
                if proxy.poll() is not None:
                    raise RuntimeError("loopback auth proxy exited before becoming ready")
                time.sleep(0.05)
            if not ready_file.exists():
                raise RuntimeError("loopback auth proxy did not become ready")

            environment = os.environ.copy()
            environment.update(
                {
                    "TURSO_EX_TEST_DIR": str(work),
                    "TURSO_EX_AUTH_PROXY_URL": f"http://127.0.0.1:{proxy_port}",
                }
            )
            subprocess.run(
                [mix, "run", "--no-compile", "scripts/local_sync_auth_recovery_acceptance.exs"],
                cwd=ROOT,
                env=environment,
                check=True,
                timeout=90,
            )
            stats = json.loads(stats_file.read_text())
            if stats["rejected_requests"] < 1 or stats["authorized_requests"] < 2:
                raise RuntimeError("auth gate did not observe the expected reject and accepted sync requests")
            print("loopback_auth_proxy_rejected_invalid_token=PASS")
            print("loopback_auth_proxy_forwarded_valid_token=PASS")
            print("cloud_connection=NONE")
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            raise
        finally:
            stop(proxy)
            stop(server)
            server_output.close()
            proxy_output.close()


if __name__ == "__main__":
    main()
