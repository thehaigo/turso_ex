#!/usr/bin/env python3
"""Synthetic offline/schema/restart acceptance against official tursodb 0.8.2."""

import hashlib
import os
import shutil
import socket
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/local_sync_offline_acceptance.exs"
DEFAULT_BINARY = "/tmp/turso-cli-0.8.2-auth-recovery-20261016/bin/tursodb"


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_for_server(port, process, log_path):
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        if process.poll() is not None:
            raise RuntimeError(f"local tursodb exited before listen; log: {log_path.read_text(errors='replace')}")
        try:
            with socket.create_connection(("127.0.0.1", port), timeout=0.2):
                return
        except OSError:
            time.sleep(0.1)
    raise RuntimeError(f"local tursodb did not listen on loopback; log: {log_path.read_text(errors='replace')}")


def stop(process):
    if process is None or process.poll() is not None:
        return
    process.terminate()
    try:
        process.wait(timeout=5)
    except subprocess.TimeoutExpired:
        process.kill()
        process.wait(timeout=5)


def family(path):
    base = Path(path)
    return [candidate for candidate in (base, Path(f"{base}-wal"), Path(f"{base}-shm")) if candidate.exists()]


def family_digest(path):
    entries = []
    for member in family(path):
        entries.append((member.name, hashlib.sha256(member.read_bytes()).hexdigest()))
    return tuple(entries)


def copy_family(source, destination):
    members = family(source)
    if not members or members[0] != Path(source):
        raise RuntimeError("standalone synthetic source database is missing")
    for member in members:
        suffix = member.name[len(Path(source).name):]
        shutil.copy2(member, Path(f"{destination}{suffix}"))


def run_mix(mix, phase, work, remote_url=None):
    environment = os.environ.copy()
    for key in list(environment):
        if key.upper().startswith(("TURSO_", "LIBSQL_")):
            environment.pop(key)
    environment.update(
        {
            "ERL_FLAGS": "+S 2:2",
            "MIX_ENV": "dev",
            "TURSO_EX_PHASE": phase,
            "TURSO_EX_TEST_DIR": str(work),
        }
    )
    if remote_url is not None:
        environment["TURSO_EX_REMOTE_URL"] = remote_url
    if phase == "safe_copy_resume":
        environment["TURSO_EX_SOURCE_COPY"] = str(work / "standalone-safe-source-copy.db")
    return subprocess.run(
        [mix, "run", "--no-compile", "scripts/local_sync_offline_acceptance.exs"],
        cwd=ROOT,
        env=environment,
        text=True,
        check=True,
        timeout=90,
    )


def run_server(binary, work, name):
    port = free_port()
    db_path = work / f"{name}-server.db"
    if db_path.exists():
        raise RuntimeError("sync server database must start empty")
    log_path = work / f"{name}-server.log"
    output = log_path.open("w")
    process = subprocess.Popen(
        [str(binary), str(db_path), "--sync-server", f"127.0.0.1:{port}"],
        cwd=work,
        stdout=output,
        stderr=subprocess.STDOUT,
    )
    try:
        wait_for_server(port, process, log_path)
    except Exception:
        stop(process)
        output.close()
        raise
    return process, output, port, db_path


def server_phase(binary, mix, work, name, phase, phase_args=None):
    process = None
    output = None
    try:
        process, output, port, server_db = run_server(binary, work, name)
        print(f"{name}_server_started_empty_on_loopback=PASS")
        if phase == "posthoc_attach":
            environment = os.environ.copy()
            for key in list(environment):
                if key.upper().startswith(("TURSO_", "LIBSQL_")):
                    environment.pop(key)
            environment.update(
                {
                    "ERL_FLAGS": "+S 2:2",
                    "MIX_ENV": "dev",
                    "TURSO_EX_PHASE": phase,
                    "TURSO_EX_TEST_DIR": str(work),
                    "TURSO_EX_REMOTE_URL": f"http://127.0.0.1:{port}",
                }
            )
            subprocess.run(
                [mix, "run", "--no-compile", "scripts/local_sync_offline_acceptance.exs"],
                cwd=ROOT,
                env=environment,
                check=True,
                timeout=90,
            )
        else:
            run_mix(mix, phase, work, f"http://127.0.0.1:{port}")
    finally:
        stop(process)
        if output is not None:
            output.close()


def main():
    binary_value = os.environ.get("TURSODB_BIN", DEFAULT_BINARY)
    binary = Path(binary_value).expanduser().resolve()
    if not binary.is_file() or not os.access(binary, os.X_OK):
        raise SystemExit("Set TURSODB_BIN to an already-installed official tursodb 0.8.2 binary.")

    version = subprocess.run(
        [str(binary), "--version"],
        text=True,
        capture_output=True,
        check=True,
        timeout=10,
    ).stdout.strip()
    if "0.8.2" not in version:
        raise SystemExit(f"Expected official tursodb 0.8.2; got {version!r}")

    mix = shutil.which("mix")
    if not mix:
        raise SystemExit("mix is not on PATH.")

    with tempfile.TemporaryDirectory(prefix="turso-ex-offline-schema-") as temporary:
        work = Path(temporary)

        # Build the primary case before any endpoint exists or is selected.
        # A new loopback URL is assigned only after this BEAM process exits.
        deferred = work / "deferred-url"
        deferred.mkdir()
        run_mix(mix, "deferred_seed", deferred)
        if any(deferred.glob("*-server.db*")):
            raise RuntimeError("deferred URL seed unexpectedly created a sync server file")
        server_phase(binary, mix, deferred, "deferred-url-sync", "deferred_sync")

        port = free_port()
        offline_url = f"http://127.0.0.1:{port}"

        # The first BEAM creates and mutates both databases before the server exists.
        run_mix(mix, "seed", work, offline_url)
        if any(work.glob("*-server.db*")):
            raise RuntimeError("the first phase unexpectedly created a sync server file")

        server_phase(binary, mix, work, "offline-sync", "sync_ready")

        # A byte-for-byte copy isolates the experimental post-hoc attachment attempt.
        standalone = work / "standalone.db"
        attach_copy = work / "standalone-attach-copy.db"
        original_before = family_digest(standalone)
        copy_family(standalone, attach_copy)
        copy_family(standalone, work / "standalone-safe-source-copy.db")
        if not original_before:
            raise RuntimeError("standalone synthetic database family is empty")

        server_phase(binary, mix, work, "posthoc-attach", "posthoc_attach")
        if family_digest(standalone) != original_before:
            raise RuntimeError("post-hoc attempt modified the original standalone database")
        print("original_standalone_unchanged_after_attach_attempt=PASS")

        # The supported recovery path copies logical rows into a new sync-ready file.
        server_phase(binary, mix, work, "safe-copy", "safe_copy_resume")
        if family_digest(standalone) != original_before:
            raise RuntimeError("safe-copy resume modified the original standalone database")
        print("original_snapshot_hash_unchanged=PASS")


if __name__ == "__main__":
    main()
