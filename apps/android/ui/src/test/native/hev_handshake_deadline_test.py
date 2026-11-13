#!/usr/bin/env python3
"""A local SOCKS peer accepts TCP but never answers authentication."""
from pathlib import Path
import socket
import sys
import threading
import time
from packet_path_integration import PacketPath

path = PacketPath(Path(sys.argv[1]), pipeline=True, connect_timeout=200)
listener = socket.socket()
listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
held = []
try:
    path.command('stopXray')
    listener.bind(('127.0.0.1', path.socks_port))
    listener.listen()
    def accept():
        conn, _ = listener.accept()
        held.append(conn)
        conn.recv(4096)  # Consume greeting/auth/request without responding.
    thread = threading.Thread(target=accept, daemon=True)
    thread.start()
    started = time.monotonic()
    flow = path.connect()
    flow.closed_by_core()
    elapsed = time.monotonic() - started
    assert elapsed < 1, elapsed
    print(f'PASS SOCKS handshake obeys connect timeout, closed in {elapsed:.3f}s instead of data-idle timeout')
finally:
    listener.close()
    for conn in held: conn.close()
    path.close()
