#!/usr/bin/env python3
"""Run synthetic sync-timeout/retry acceptance against official tursodb 0.8.2."""

import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DELAY_SECONDS = 1.25


def free_port(used):
    while True:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        if port not in used:
            used.add(port)
            return port


def wait_for_server(port, process, log_path):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"tursodb exited early; log: {log_path.read_text(errors='replace')}")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError(f"tursodb did not listen on loopback; log: {log_path.read_text(errors='replace')}")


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
        raise SystemExit(f"TURSODB_BIN is not an executable file: {binary}")

    version = subprocess.run(
        [str(binary), "--version"],
        text=True,
        capture_output=True,
        check=True,
        timeout=10,
    ).stdout.strip()
    if "0.8.2" not in version:
        raise SystemExit(f"Expected official tursodb 0.8.2; got: {version!r}")

    mix = shutil.which("mix")
    if not mix:
        raise SystemExit("mix is not on PATH.")

    used = set()
    server_port = free_port(used)
    proxy_port = free_port(used)

    with tempfile.TemporaryDirectory(prefix="turso-ex-sync-timeout-") as temporary:
        work = Path(temporary)
        server_log = work / "tursodb.log"
        proxy_log = work / "proxy.log"
        ready_file = work / "proxy.ready"
        server_output = server_log.open("w")
        proxy_output = proxy_log.open("w")
        server = None
        proxy = None

        try:
            server = subprocess.Popen(
                [
                    str(binary),
                    str(work / "server.db"),
                    "--sync-server",
                    f"127.0.0.1:{server_port}",
                ],
                cwd=work,
                stdout=server_output,
                stderr=subprocess.STDOUT,
            )
            wait_for_server(server_port, server, server_log)

            proxy = subprocess.Popen(
                [
                    sys.executable,
                    str(ROOT / "scripts/local_sync_delay_proxy.py"),
                    "--listen-port",
                    str(proxy_port),
                    "--upstream-port",
                    str(server_port),
                    "--delay-seconds",
                    str(DELAY_SECONDS),
                    "--ready-file",
                    str(ready_file),
                ],
                cwd=ROOT,
                stdout=proxy_output,
                stderr=subprocess.STDOUT,
            )

            deadline = time.monotonic() + 10
            while not ready_file.exists() and time.monotonic() < deadline:
                if proxy.poll() is not None:
                    raise RuntimeError(f"delay proxy exited early; log: {proxy_log.read_text(errors='replace')}")
                time.sleep(0.05)
            if not ready_file.exists():
                raise RuntimeError("delay proxy did not become ready")

            environment = os.environ.copy()
            environment.update(
                {
                    "TURSO_EX_TEST_DIR": str(work),
                    "TURSO_EX_PROXY_URL": f"http://127.0.0.1:{proxy_port}",
                    "TURSO_EX_SERVER_URL": f"http://127.0.0.1:{server_port}",
                    "TURSO_EX_DELAY_MS": str(round(DELAY_SECONDS * 1_000)),
                }
            )
            subprocess.run(
                [mix, "run", "scripts/local_sync_timeout_acceptance.exs"],
                cwd=ROOT,
                env=environment,
                check=True,
                timeout=90,
            )
        except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
            raise
        finally:
            stop(proxy)
            stop(server)
            server_output.close()
            proxy_output.close()
            server_text = server_log.read_text(errors="replace")
            diagnostic_lines = [
                line for line in server_text.splitlines()
                if "no such table: turso_sync_last_change_id" in line
            ]
            print(f"server_missing_sync_metadata_diagnostic_count={len(diagnostic_lines)}")
            for line in diagnostic_lines:
                print(f"server_diagnostic={line}")


if __name__ == "__main__":
    main()
