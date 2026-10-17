#!/usr/bin/env python3
"""Delay the first loopback sync request, then relay TCP traffic unchanged."""

import argparse
import select
import socket
import threading
import time
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument("--listen-port", type=int, required=True)
parser.add_argument("--upstream-port", type=int, required=True)
parser.add_argument("--delay-seconds", type=float, required=True)
parser.add_argument("--ready-file", required=True)
args = parser.parse_args()

lock = threading.Lock()
first_connection = True


def relay(client):
    global first_connection
    with lock:
        delayed = first_connection
        first_connection = False

    upstream = None
    try:
        if delayed:
            time.sleep(args.delay_seconds)

        upstream = socket.create_connection(("127.0.0.1", args.upstream_port), timeout=10)
        client.setblocking(False)
        upstream.setblocking(False)
        peers = (client, upstream)

        while True:
            readable, _, exceptional = select.select(peers, [], peers, 10)
            if exceptional:
                return
            if not readable:
                continue

            for source in readable:
                try:
                    data = source.recv(65536)
                except BlockingIOError:
                    continue
                if not data:
                    return
                destination = upstream if source is client else client
                destination.sendall(data)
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
Path(args.ready_file).write_text("ready" + chr(10))

while True:
    client, _ = listener.accept()
    threading.Thread(target=relay, args=(client,), daemon=True).start()
