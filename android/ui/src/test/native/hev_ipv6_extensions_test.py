#!/usr/bin/env python3
"""Real IPv6 packets through vendored lwIP/HEV and Xray, without a system TUN."""
import json
from pathlib import Path
import select
import socket
import struct
import sys
import time
import packet_path_integration as fixture

SOURCE = socket.inet_pton(socket.AF_INET6, '2001:db8::2')
DESTINATION = socket.inet_pton(socket.AF_INET6, '2001:db8::8')

def ip6(next_header, body):
    return struct.pack('!IHBB16s16s', 6<<28, len(body), next_header, 64, SOURCE, DESTINATION)+body

def udp6(sport, dport, body):
    packet = struct.pack('!HHHH', sport, dport, len(body)+8, 0)+body
    pseudo = SOURCE+DESTINATION+struct.pack('!I3xB', len(packet), 17)
    check = fixture.checksum(pseudo+packet) or 65535
    return packet[:6]+struct.pack('!H', check)+packet[8:]

def receive(path, port, timeout=1):
    deadline = time.monotonic()+timeout
    while time.monotonic()<deadline:
        if not select.select([path.packet],[],[],max(0,deadline-time.monotonic()))[0]: break
        packet=path.packet.recv(65536)
        if packet[0]>>4!=6 or packet[6]!=17: continue
        body=packet[40:]
        if struct.unpack('!H',body[2:4])[0]!=port: continue
        assert fixture.checksum(packet[8:40]+struct.pack('!I3xB',len(body),17)+body)==0
        return body[8:]
    raise AssertionError('IPv6 UDP response missing')

build=Path(sys.argv[1])
path=fixture.PacketPath(build,pipeline=True)
try:
    path.command('stopXray')
    path.config['outbounds'][0]['settings']={'redirect':f'127.0.0.2:{path.servers.udp_port}'}
    path.command('runXray',{'xrayJson':json.dumps(path.config)})
    for name, header in [('plain',None),('destination-options',60),('hop-by-hop',0)]:
        data=f'IPv6 {name}'.encode()
        packet=udp6(21000,path.servers.udp_port,data)
        path.packet.send(ip6(17,packet) if header is None else ip6(header,bytes([17,0,1,4,0,0,0,0])+packet))
        assert receive(path,21000)==data
        print('PASS IPv6 '+name,flush=True)
    # Reassembly must restart extension parsing from the reassembled IPv6 header.
    data=b'fragmented IPv6 UDP '+b'x'*100
    packet=udp6(21001,path.servers.udp_port,data)
    cut=64
    path.packet.send(ip6(44,struct.pack('!BBHI',17,0,1,12345)+packet[:cut]))
    path.packet.send(ip6(44,struct.pack('!BBHI',17,0,cut,12345)+packet[cut:]))
    received=receive(path,21001)
    assert received==data,(len(received),len(data),received.hex(),data.hex())
    print('PASS IPv6 fragment reassembly',flush=True)
finally:
    path.close()
