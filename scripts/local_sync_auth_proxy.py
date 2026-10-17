#!/usr/bin/env python3
"""Loopback-only synthetic Bearer-token gate for the local Turso sync server.

It rejects every request except one fixed synthetic test token. Authorized
requests are forwarded to the loopback-only tursodb server. It never logs or
persists request headers or token values; its stats file contains counts only.
"""

import argparse
import json
import os
import select
import socket
import threading
from pathlib import Path

SYNTHETIC_VALID_TOKEN = b"synthetic-local-auth-recovery-token"
MAX_HEADER_BYTES = 65_536

parser = argparse.ArgumentParser()
parser.add_argument("--listen-port", type=int, required=True)
parser.add_argument("--upstream-port", type=int, required=True)
parser.add_argument("--ready-file", required=True)
parser.add_argument("--stats-file", required=True)
args = parser.parse_args()

if not (1 <= args.listen_port <= 65535 and 1 <= args.upstream_port <= 65535):
    raise SystemExit("ports must be valid TCP ports")

counts = {"authorized_requests": 0, "rejected_requests": 0}
counts_lock = threading.Lock()


def write_counts():
    path = Path(args.stats_file)
    temporary = path.with_suffix(path.suffix + ".tmp")
    with counts_lock:
        payload = json.dumps(counts, sort_keys=True) + "\n"
    temporary.write_text(payload)
    os.replace(temporary, path)


def record(name):
    with counts_lock:
        counts[name] += 1
    write_counts()


def receive_headers(client):
    data = bytearray()
    while b"\r\n\r\n" not in data:
        chunk = client.recv(4096)
        if not chunk:
            return None
        data.extend(chunk)
        if len(data) > MAX_HEADER_BYTES:
            return None
    return bytes(data)


def authorized(request):
    header_block = request.split(b"\r\n\r\n", 1)[0]
    for line in header_block.split(b"\r\n")[1:]:
        name, separator, value = line.partition(b":")
        if separator and name.strip().lower() == b"authorization":
            return value.strip() == b"Bearer " + SYNTHETIC_VALID_TOKEN
    return False


def relay(client, upstream):
    client.setblocking(False)
    upstream.setblocking(False)
    peers = (client, upstream)
    while True:
        readable, _, exceptional = select.select(peers, [], peers, 30)
        if exceptional or not readable:
            return
        for source in readable:
            try:
                data = source.recv(65_536)
            except BlockingIOError:
                continue
            if not data:
                return
            destination = upstream if source is client else client
            destination.sendall(data)


def handle(client):
    upstream = None
    try:
        client.settimeout(10)
        request = receive_headers(client)
        if request is None:
            return
        if not authorized(request):
            record("rejected_requests")
            client.sendall(
                b"HTTP/1.1 401 Unauthorized\r\n"
                b"Content-Type: text/plain\r\n"
                b"Content-Length: 12\r\n"
                b"Connection: close\r\n\r\n"
                b"Unauthorized"
            )
            return
        upstream = socket.create_connection(("127.0.0.1", args.upstream_port), timeout=10)
        upstream.sendall(request)
        record("authorized_requests")
        relay(client, upstream)
    except OSError:
        return
    finally:
        client.close()
        if upstream is not None:
            upstream.close()


listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
listener.bind(("127.0.0.1", args.listen_port))
listener.listen(32)
Path(args.ready_file).write_text("ready\n")
write_counts()

while True:
    connection, _peer = listener.accept()
    threading.Thread(target=handle, args=(connection,), daemon=True).start()
