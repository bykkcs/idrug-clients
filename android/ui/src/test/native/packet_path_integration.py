#!/usr/bin/env python3
"""Production HEV/lwIP -> authenticated SOCKS -> patched Xray -> echo server.
Only Android's TUN descriptor is replaced by a datagram socket pair. No ADB/root.
"""
import argparse
import collections
import json
import os
from pathlib import Path
import select
import signal
import socket
import struct
import subprocess
import threading
import time

SRC = socket.inet_aton('192.0.2.2')
DST = socket.inet_aton('127.0.0.2')


def checksum(data):
    data += b'\0' * (len(data) % 2)
    value = sum(struct.unpack('!%dH' % (len(data) // 2), data))
    while value >> 16:
        value = (value & 65535) + (value >> 16)
    return (~value) & 65535


def ipv4(proto, body):
    header = struct.pack('!BBHHHBBH4s4s', 0x45, 0, 20 + len(body), 0, 0, 64, proto, 0, SRC, DST)
    return header[:10] + struct.pack('!H', checksum(header)) + header[12:] + body


def tcp_packet(sport, dport, seq, ack, flags, body=b''):
    header = struct.pack('!HHIIBBHHH', sport, dport, seq, ack, 0x50, flags, 65535, 0, 0)
    total = header + body
    value = checksum(SRC + DST + struct.pack('!BBH', 0, 6, len(total)) + total)
    return ipv4(6, total[:16] + struct.pack('!H', value) + total[18:])


def udp_packet(sport, dport, body):
    # IPv4 allows an omitted UDP checksum; HEV's outgoing SOCKS datagram is real.
    return ipv4(17, struct.pack('!HHHH', sport, dport, 8 + len(body), 0) + body)


class EchoServers:
    def __init__(self):
        self.udp_events = collections.deque(maxlen=8)
        self.tcp = socket.socket()
        self.tcp.bind(('127.0.0.2', 0))
        self.tcp.listen()
        self.udp = socket.socket(type=socket.SOCK_DGRAM)
        self.udp.bind(('127.0.0.2', 0))
        self.tcp_port, self.udp_port = self.tcp.getsockname()[1], self.udp.getsockname()[1]
        threading.Thread(target=self.accept, daemon=True).start()
        threading.Thread(target=self.datagrams, daemon=True).start()

    def accept(self):
        while True:
            try:
                conn, _ = self.tcp.accept()
            except OSError:
                return
            threading.Thread(target=self.echo, args=(conn,), daemon=True).start()

    def echo(self, conn):
        with conn:
            try:
                while data := conn.recv(65536):
                    conn.sendall(data)
            except OSError:
                pass

    def datagrams(self):
        while True:
            try:
                data, addr = self.udp.recvfrom(65536)
                self.udp_events.append((time.monotonic(), len(data), addr))
                self.udp.sendto(data, addr)
            except OSError:
                return

    def close(self):
        self.tcp.close()
        self.udp.close()


class PacketPath:
    def __init__(self, build, pipeline=False, connect_timeout=10000):
        self.build = build
        self.servers = EchoServers()
        self.pending = collections.defaultdict(collections.deque)
        self.next_port = 20000
        self.logs = []
        self.children = []
        self.packet, peer = socket.socketpair(socket.AF_UNIX, socket.SOCK_DGRAM)
        self.packet.setblocking(False)
        reservation = socket.socket()
        reservation.bind(('127.0.0.1', 0))
        self.socks_port = reservation.getsockname()[1]
        reservation.close()
        self.config = {
            'log': {'loglevel': 'none'},
            'inbounds': [{'tag':'socks', 'listen':'127.0.0.1', 'port':self.socks_port,
                          'protocol':'socks', 'settings': {'auth':'password', 'udp':True,
                          'accounts':[{'user':'fixture', 'pass':'local-regression-only'}]}}],
            'outbounds': [{'tag':'echo', 'protocol':'freedom'}]}
        self.xray = self.spawn([str(build/'xray-runner')], 'xray-runtime.log', pipe=True)
        self.command('runXray', {'xrayJson':json.dumps(self.config)})
        cfg = build/'hev.yaml'
        cfg.write_text(f'''tunnel:
  mtu: 1500
  ipv4: 192.0.2.2
socks5:
  address: 127.0.0.1
  port: {self.socks_port}
  username: fixture
  password: local-regression-only
  udp: udp
  pipeline: {str(pipeline).lower()}
misc:
  task-stack-size: 86016
  tcp-buffer-size: 65536
  udp-recv-buffer-size: 524288
  udp-copy-buffer-nums: 8
  max-session-count: 256
  connect-timeout: {connect_timeout}
  tcp-read-write-timeout: 300000
  udp-read-write-timeout: 60000
  log-file: stderr
  log-level: error
''')
        self.hev = self.spawn([str(build/'hev-runner'), str(cfg), str(peer.fileno())],
                              'hev-runtime.log', pass_fds=(peer.fileno(),))
        peer.close()

    def spawn(self, args, name, pipe=False, **kwargs):
        log = open(self.build/name, 'w')
        self.logs.append(log)
        proc = subprocess.Popen(args, stdin=subprocess.PIPE if pipe else subprocess.DEVNULL,
                                stdout=subprocess.PIPE if pipe else log, stderr=log,
                                bufsize=0, **kwargs)
        self.children.append(proc)
        return proc

    def command(self, method, payload=None):
        self.xray.stdin.write((json.dumps({'apiVersion':3, 'method':method, 'payload':payload or {}})+'\n').encode())
        self.xray.stdin.flush()
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if not select.select([self.xray.stdout], [], [], max(0, deadline-time.monotonic()))[0]:
                break
            line = self.xray.stdout.readline()
            if not line:
                raise AssertionError('Xray runner exited')
            try:
                result = json.loads(line)
            except ValueError:
                continue
            assert result.get('success'), result
            return result
        # Preserve the blocked Go call stack before fixture cleanup terminates
        # this child. This is test instrumentation, never Android app behavior.
        if self.xray.poll() is None:
            self.xray.send_signal(signal.SIGQUIT)
            try:
                self.xray.wait(timeout=2)
            except subprocess.TimeoutExpired:
                pass
        raise AssertionError(f'Xray {method} exceeded 5 seconds')

    def receive(self, proto, port, timeout=2):
        key = (proto, port)
        if self.pending[key]:
            return self.pending[key].popleft()
        deadline = time.monotonic()+timeout
        while time.monotonic() < deadline:
            assert self.hev.poll() is None, f'HEV exited: {self.hev.returncode}'
            if not select.select([self.packet], [], [], max(0, deadline-time.monotonic()))[0]:
                break
            packet = self.packet.recv(65536)
            if packet[0] >> 4 != 4:
                continue  # lwIP also emits IPv6 neighbour-discovery maintenance
            iplen = (packet[0] & 15)*4
            assert checksum(packet[:iplen]) == 0
            body = packet[iplen:]
            incoming = (packet[9], struct.unpack('!H', body[2:4])[0])
            if incoming == key:
                return body
            self.pending[incoming].append(body)
        raise AssertionError(f'No traffic for protocol={proto}, port={port} within {timeout}s')

    def udp(self, data, sport=19001):
        self.packet.send(udp_packet(sport, self.servers.udp_port, data))
        body = self.receive(17, sport)
        assert body[8:] == data, (body[8:], data)

    def connect(self):
        self.next_port += 1
        return TcpFlow(self, self.next_port, self.servers.tcp_port)

    def close(self):
        for proc in reversed(self.children):
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()
        self.servers.close()
        self.packet.close()
        for log in self.logs:
            log.close()


class TcpFlow:
    def __init__(self, path, sport, dport):
        self.path, self.sport, self.dport = path, sport, dport
        self.seq, self.ack = 1000, 0
        self.send(2)
        syn = path.receive(6, sport)
        assert syn[13] & 0x12 == 0x12, syn.hex()
        self.ack = struct.unpack('!I', syn[4:8])[0]+1
        self.seq += 1
        self.send(16)

    def send(self, flags, data=b''):
        self.path.packet.send(tcp_packet(self.sport, self.dport, self.seq, self.ack, flags, data))
        self.seq += len(data)

    def echo(self, data):
        for offset in range(0, len(data), 1200):
            self.send(24, data[offset:offset+1200])
        response = b''
        while len(response) < len(data):
            packet = self.path.receive(6, self.sport)
            assert not packet[13] & 5, f'unexpected FIN/RST: {packet.hex()}'
            payload = packet[(packet[12] >> 4)*4:]
            if payload:
                seq = struct.unpack('!I', packet[4:8])[0]
                assert seq == self.ack, (seq, self.ack)
                response += payload
                self.ack += len(payload)
                self.send(16)
        assert response == data

    def closed_by_core(self):
        while True:
            packet = self.path.receive(6, self.sport)
            if packet[13] & 5:
                self.send(20)  # reset the application's retired stream immediately
                return

    def close(self):
        self.send(20)


def sample(proc):
    status = Path(f'/proc/{proc.pid}/status').read_text()
    rss = int(next(line.split()[1] for line in status.splitlines() if line.startswith('VmRSS:')))
    return rss, len(list(Path(f'/proc/{proc.pid}/fd').iterdir())), len(list(Path(f'/proc/{proc.pid}/task').iterdir()))


def run(build, cycles, duration, pipeline=False):
    path = PacketPath(build, pipeline)
    start = time.monotonic()
    max_recovery = 0
    baseline = None
    completed = 0
    memory_baseline = None
    try:
        for cycle in range(cycles if not duration else 10000000):
            if duration and time.monotonic()-start >= duration:
                break
            flow = path.connect()
            flow.echo(b'production HEV TCP payload '+bytes([cycle%256])*4096)
            path.udp(b'production HEV UDP before core replacement')
            t0 = time.monotonic()
            path.command('stopXray')
            stopped = time.monotonic()
            flow.closed_by_core()
            notified = time.monotonic()
            path.command('runXray', {'xrayJson':json.dumps(path.config)})
            restarted = time.monotonic()
            # Reuse precisely the old UDP source/destination, exercising stale association cleanup.
            path.udp(b'UDP after replacement '+str(cycle).encode())
            udp_ready = time.monotonic()
            new_flow = path.connect()
            new_flow.echo(b'TCP after replacement '+str(cycle).encode())
            new_flow.close()
            max_recovery = max(max_recovery, time.monotonic()-t0)
            if not duration and cycle < 5:
                print(f'cycle={cycle+1} stop={stopped-t0:.4f}s fin={notified-stopped:.4f}s start={restarted-notified:.4f}s '
                      f'udp={udp_ready-restarted:.4f}s tcp={time.monotonic()-udp_ready:.4f}s', flush=True)
            completed += 1
            if (cycle+1) % 50 == 0:
                current = (sample(path.hev), sample(path.xray))
                if baseline is None:
                    baseline = current
                for label, now, before, limits in zip(('HEV', 'Xray'), current, baseline,
                                                       ((32768, 16, 2), (262144, 64, 32))):
                    assert all(a <= b+c for a,b,c in zip(now, before, limits)), (label, now, before)

                memory = path.command('fixtureMemory')
                if memory_baseline is None:
                    memory_baseline = memory
                assert memory['heap'] <= memory_baseline['heap'] + 32*1024*1024, memory
                assert memory['goroutines'] <= memory_baseline['goroutines'] + 64, memory
                print(f'cycles={cycle+1} elapsed={time.monotonic()-start:.1f}s maxRecovery={max_recovery:.4f}s '
                      f'hev(rssKiB,fd,threads)={sample(path.hev)} xray={sample(path.xray)} nativeHeap={memory["heap"]} goroutines={memory["goroutines"]}', flush=True)
            if duration:
                time.sleep(.4)
        print(f'PASS packet path: {completed} generations; TCP/UDP exact bytes; stale TCP closed; '
              f'TUN/HEV retained; maxRecovery={max_recovery:.4f}s', flush=True)
    except AssertionError:
        print(f'FAIL cycle={completed} elapsed={time.monotonic()-start:.3f}s '
              f'echoUDP={list(path.servers.udp_events)}', flush=True)
        if path.xray.poll() is None:
            # Host-only fixture: keep all goroutine stacks in xray-runtime.log.
            path.xray.send_signal(signal.SIGQUIT)
            try:
                path.xray.wait(2)
            except subprocess.TimeoutExpired:
                pass
        raise
    finally:
        path.close()

if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('build', type=Path)
    parser.add_argument('--cycles', type=int, default=100)
    parser.add_argument('--duration', type=float, default=0)
    parser.add_argument('--pipeline', action='store_true')
    args = parser.parse_args()
    run(args.build, args.cycles, args.duration, args.pipeline)
