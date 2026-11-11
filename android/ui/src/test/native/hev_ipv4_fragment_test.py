#!/usr/bin/env python3
"""IP reassembly must forward the complete datagram, including chained pbufs."""
from pathlib import Path
import struct
import sys
import packet_path_integration as fixture

path=fixture.PacketPath(Path(sys.argv[1]),pipeline=True)
try:
    for cycle in range(20):
        port=24000+cycle
        data=b'fragmented IPv4 payload '+bytes([cycle])*1100
        udp=struct.pack('!HHHH',port,path.servers.udp_port,len(data)+8,0)+data
        chunks=[udp[i:i+800] for i in range(0,len(udp),800)]
        for i,body in enumerate(chunks):
            header=struct.pack('!BBHHHBBH4s4s',0x45,0,20+len(body),1234+cycle,
                               i*100+(0x2000 if i<len(chunks)-1 else 0),64,17,0,fixture.SRC,fixture.DST)
            path.packet.send(header[:10]+struct.pack('!H',fixture.checksum(header))+header[12:]+body)
        got=path.receive(17,port)[8:]
        assert got==data,(len(got),len(data))
    print('PASS 20 fragmented IPv4 datagrams; all reassembled bytes preserved')
finally:
    path.close()
