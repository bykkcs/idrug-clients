"""Linux loopback load test using the fixture from scripts/test-packet-path.sh --build-only.

Usage: python3 ui/src/test/native/packet_pressure_test.py FIXTURE_DIR [--rounds 4096]
Only the receiving end of the emulated TUN is stalled. No device or VPN is needed.
"""
import argparse
import collections
import fcntl
import select
import socket
import struct
import termios
import time
from pathlib import Path
import packet_path_integration as fixture


class PathUnderLoad(fixture.PacketPath):
    def spawn(self, args, name, **kwargs):
        if 'pass_fds' in kwargs:
            # Observe occupancy on the HEV side of the emulated TUN, without
            # draining packets on behalf of HEV.
            self.peer = socket.fromfd(kwargs['pass_fds'][0], socket.AF_UNIX, socket.SOCK_DGRAM)
            # Bound this test socket even when the host has a large default.
            self.peer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 96 * 1024)
        return super().spawn(args, name, **kwargs)


def sample(path, phase):
    assert all(c.poll() is None for c in path.children)
    print(phase, 'rssKiB,fd,threads HEV=',fixture.sample(path.hev),'Xray=',fixture.sample(path.xray))


def payload(flow, seq):
    return struct.pack('!II', flow, seq) + bytes([seq % 256]) * 1192


def pressure(path, epoch, count=512):
    sport = 19001
    path.servers.udp_events = collections.deque(maxlen=count + 64)
    path.udp(b'warm'+bytes([epoch]), sport)
    _, _, peer = path.servers.udp_events[-1]
    # Simulate the OS temporarily failing to consume packets returned by HEV.
    for i in range(count):
        assert select.select([], [path.packet], [], 1)[1]
        path.packet.send(fixture.udp_packet(sport, path.servers.udp_port, payload(epoch, i)))
        if (i + 1) % 8 == 0:
            time.sleep(.001)
    deadline = time.monotonic() + 3
    while len(path.servers.udp_events) < count + 1 and time.monotonic() < deadline:
        time.sleep(.01)
    time.sleep(.08)
    sndbuf = path.peer.getsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF)
    queued = struct.unpack('I', fcntl.ioctl(path.peer, termios.TIOCOUTQ, bytes(4)))[0]
    observed = len(path.servers.udp_events)-1
    responses = set()
    while select.select([path.packet], [], [], .05)[0]:
        body = path.receive(17, sport, timeout=1)[8:]
        seq = struct.unpack('!I', body[4:8])[0]
        assert 0 <= seq < count and body == payload(epoch, seq) and seq not in responses
        responses.add(seq)
    print(f'pressure={epoch} sent={count} echo_server_seen={observed} queued={queued}/{sndbuf} returned={len(responses)} lost={count-len(responses)}')
    assert queued >= sndbuf and observed == count and 0 < len(responses) < count
    # Renew traffic on the exact same tuple and check the same server-side socket.
    start = time.monotonic()
    path.udp(b'resume'+bytes([epoch]), sport)
    first = time.monotonic()-start
    for i in range(32):
        path.udp(payload(100+epoch, i), sport)
    assert all(p == peer for _,_,p in path.servers.udp_events)
    print(f'pressure={epoch} resumed_same_peer=33/33 first_reply_ms={1000*first:.2f}')


def mixed(path, rounds, udp_count=16, tcp_count=4):
    ports = range(19001, 19001+udp_count)
    for p in ports:
        path.udp(b'udp-init', p)
    flows = [path.connect() for _ in range(tcp_count)]
    for f in flows:
        f.echo(b'tcp-init')
    sample(path, 'warm')
    started = time.monotonic()
    for seq in range(rounds):
        # Keep all flows in flight together. Each tuple has one outstanding echo.
        for p in ports:
            path.packet.send(fixture.udp_packet(p, path.servers.udp_port, payload(p, seq)))
        for f in flows:
            f.send(24, payload(f.sport, seq))
        for p in ports:
            assert path.receive(17, p)[8:] == payload(p, seq)
        for f in flows:
            expected = payload(f.sport, seq)
            while expected:
                packet = path.receive(6, f.sport)
                assert not packet[13] & 5
                data = packet[4*(packet[12] >> 4):]
                if not data:
                    continue
                assert struct.unpack('!I', packet[4:8])[0] == f.ack and expected.startswith(data)
                expected = expected[len(data):]
                f.ack += len(data)
                f.send(16)
        if (seq+1) % 1024 == 0:
            sample(path, f'round={seq+1}')
    elapsed = time.monotonic()-started
    total = rounds*1200*(udp_count+tcp_count)
    print(f'PASS mixed: streams UDP={udp_count} TCP={tcp_count} UDP_echo={udp_count*rounds} TCP_echo={tcp_count*rounds} payload_one_way={total} elapsed_s={elapsed:.3f} echo_MBps={total/elapsed/1e6:.2f}')
    for flow in flows:
        flow.close()

if __name__ == '__main__':
    assert fixture.DST == socket.inet_aton('127.0.0.2')
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('fixture', type=Path)
    parser.add_argument('--rounds', type=int, default=4096)
    args = parser.parse_args()
    if args.rounds < 1:
        parser.error('rounds must be positive')
    path = PathUnderLoad(args.fixture, pipeline=True)
    try:
        for i in range(5):
            pressure(path, i)
        mixed(path, args.rounds)
        pressure(path, 5)
    finally:
        path.peer.close()
        path.close()
    print('child_exit',path.hev.returncode,path.xray.returncode)
    assert 'DATA RACE' not in (args.fixture / 'xray-runtime.log').read_text()
    print('PASS pressure + mixed')
