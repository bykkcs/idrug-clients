#!/usr/bin/env python3
"""Real HEV -> authenticated SOCKS -> VLESS/TLS transport -> remote Xray -> echo.
Host-only, no ADB. Certificate verification stays enabled against a fixture CA.
"""
import argparse,copy,json,socket,subprocess,time
from pathlib import Path
from types import SimpleNamespace
from packet_path_integration import PacketPath,sample

UUID='e8fa032f-4a20-4db2-a88c-2a3d9de85c69'

def run(build, protocol, cycles, settle_seconds=0, server_restart_cycles=0, server_restart_mode='process'):
    build.mkdir(parents=True,exist_ok=True)
    cert,key=build/'fixture.crt',build/'fixture.key'
    subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-nodes','-days','1',
        '-subj','/CN=localhost','-addext','subjectAltName=DNS:localhost',
        '-keyout',str(key),'-out',str(cert)],check=True,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    path=PacketPath(build,pipeline=True)
    try:
        server=path.spawn([str(build/'xray-runner')],'server-runtime.log',pipe=True)
        remote=SimpleNamespace(xray=server)
        with socket.socket() as reservation:
            reservation.bind(('127.0.0.1',0));port=reservation.getsockname()[1]
        stream={'network':protocol,'security':'tls','tlsSettings':{'serverName':'localhost'}}
        if protocol=='grpc': stream['grpcSettings']={'serviceName':'idrug-fixture'}
        if protocol=='ws': stream['wsSettings']={'path':'/idrug-fixture'}
        if protocol=='xhttp': stream['xhttpSettings']={'path':'/idrug-fixture','mode':'auto'}
        server_stream=copy.deepcopy(stream)
        server_stream['tlsSettings']['certificates']=[{'certificateFile':str(cert),'keyFile':str(key),'oneTimeLoading':True}]
        stream['tlsSettings']['certificates']=[{'usage':'verify','certificateFile':str(cert),'oneTimeLoading':True}]
        config={'log':{'loglevel':'debug','error':str(build/'server-debug.log')},'inbounds':[{'listen':'127.0.0.1','port':port,
            'protocol':'vless','settings':{'clients':[{'id':UUID}],'decryption':'none'},'streamSettings':server_stream}],
            'outbounds':[{'protocol':'freedom','settings':{'finalRules':[{'action':'allow','ip':['127.0.0.2/32']}]}}]}
        PacketPath.command(remote,'runXray',{'xrayJson':json.dumps(config)})
        server_baseline = sample(server)[1]
        path.config['log']={'loglevel':'debug','error':str(build/'client-debug.log')}
        path.config['outbounds']=[{'protocol':'vless','settings':{'vnext':[{'address':'127.0.0.1','port':port,
            'users':[{'id':UUID,'encryption':'none'}]}]},'streamSettings':stream}]
        path.command('stopXray');path.command('runXray',{'xrayJson':json.dumps(path.config)})
        start=time.monotonic();worst=0
        for cycle in range(cycles):
            flow=path.connect();flow.echo(b'before idle '+bytes([cycle%256])*4096)
            path.udp(b'UDP before idle')
            path.command('fixtureIdleExit')
            flow.echo(b'active stream survives idle retirement')
            fresh=path.connect();fresh.echo(b'new stream after idle retirement');fresh.close()
            path.udp(b'UDP after idle retirement')
            t=time.monotonic();path.command('stopXray');flow.closed_by_core()
            path.command('runXray',{'xrayJson':json.dumps(path.config)})
            path.udp(b'UDP after core recovery '+str(cycle).encode())
            fresh=path.connect();fresh.echo(b'TCP after core recovery');fresh.close()
            worst=max(worst,time.monotonic()-t)
        print(f'PASS VLESS/{protocol}/TLS verified: {cycles} idle exits + core replacements; TCP/UDP exact bytes; '
              f'active stream preserved on drain; elapsed={time.monotonic()-start:.3f}s worstRecovery={worst:.3f}s '
              f'client={sample(path.xray)} server={sample(server)}',flush=True)
        for cycle in range(server_restart_cycles):
            # The Android-side core and its TUN/HEV remain alive. Exercise
            # native pool repair after a real remote service close/restart.
            old=path.connect();old.echo(b'before remote service restart')
            if server_restart_mode == 'process':
                server.terminate()
                server.wait(timeout=5)
            else:
                PacketPath.command(remote,'stopXray')
            old.closed_by_core()
            if server_restart_mode == 'process':
                server=path.spawn([str(build/'xray-runner')],f'server-runtime-{cycle}.log',pipe=True)
                remote=SimpleNamespace(xray=server)
            PacketPath.command(remote,'runXray',{'xrayJson':json.dumps(config)})
            recovered=path.connect();recovered.echo(b'after remote service restart');recovered.close()
            path.udp(b'UDP after remote service restart '+str(cycle).encode())
        if server_restart_cycles:
            print(f'PASS {server_restart_cycles} remote {server_restart_mode} restarts with unchanged client runtime/TUN: {protocol}',flush=True)
        if settle_seconds:
            # XUDP intentionally keeps detached server sessions for one minute;
            # the minute cleanup sweep may run just before the last expiry.
            # Observe that lifecycle rather than misreporting cached FDs as leaks.
            path.command('stopXray')
            deadline=time.monotonic()+settle_seconds
            while time.monotonic()<deadline:
                time.sleep(min(10,deadline-time.monotonic()))
                print(f'XUDP expiry: server={sample(server)} baselineFD={server_baseline}',flush=True)
            final_fds=sample(server)[1]
            assert final_fds <= server_baseline+2, (server_baseline,final_fds)
            print(f'PASS detached XUDP sessions released: baselineFD={server_baseline} finalFD={final_fds}',flush=True)
    finally:path.close()

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('build',type=Path);p.add_argument('--protocol',required=True,choices=['raw','ws','grpc','xhttp']);p.add_argument('--cycles',type=int,default=50);p.add_argument('--settle-seconds',type=float,default=0);p.add_argument('--server-restart-cycles',type=int,default=0);p.add_argument('--server-restart-mode',choices=['process','runtime'],default='process')
    a=p.parse_args();run(a.build,a.protocol,a.cycles,a.settle_seconds,a.server_restart_cycles,a.server_restart_mode)
