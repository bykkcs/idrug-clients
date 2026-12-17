"""Run locally on macOS. Never upload profiles or signing keys."""
import argparse
import datetime
import hashlib
import pathlib
import plistlib
import subprocess
import sys

def check(ok, reason):
    if not ok:
        sys.exit(reason)

def run(*cmd):
    return subprocess.check_output(cmd, stderr=subprocess.DEVNULL)

def verify(profile, bundle, udid, cert, tunnel=True):
    doc = plistlib.loads(run('security','cms','-D','-i',profile))
    ent = doc['Entitlements']
    team = doc['TeamIdentifier'][0]
    check(doc['ExpirationDate'] > datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None), 'Profile expired')
    check(udid in doc.get('ProvisionedDevices',[]), 'Device absent')
    check(ent.get('com.apple.developer.team-identifier') == team, 'Team mismatch')
    check(ent.get('application-identifier') == doc['ApplicationIdentifierPrefix'][0]+'.'+bundle, 'App ID mismatch')
    if tunnel:
        check("group.pw.idrug.connections" in ent.get("com.apple.security.application-groups", []), "Missing iDrug App Group on " + bundle)
        check('packet-tunnel-provider' in ent.get('com.apple.developer.networking.networkextension',[]), 'Missing packet tunnel')
    check(cert in doc['DeveloperCertificates'], 'Certificate mismatch')
    print(bundle, 'OK', 'App groups', bool(ent.get('com.apple.security.application-groups')), 'Keychain groups', bool(ent.get('keychain-access-groups')))
    return team

if __name__ == '__main__':
    p = argparse.ArgumentParser()
    p.add_argument('app')
    p.add_argument('extension')
    p.add_argument('certificate',type=pathlib.Path,help='Public DER .cer only')
    p.add_argument('udid')
    p.add_argument('--live', required=True, help='LiveVPN provisioning profile')
    p.add_argument('--bundle', default='pw.idrug.connections')
    args = p.parse_args()
    cert = args.certificate.read_bytes()
    check(subprocess.call(['openssl','x509','-inform','DER','-in',str(args.certificate),'-noout','-checkend','0']) == 0,'Certificate expired')
    check(verify(args.app,args.bundle,args.udid,cert) == verify(args.extension,args.bundle+'.PacketTunnel',args.udid,cert) == verify(args.live,args.bundle+'.LiveVPN',args.udid,cert,tunnel=False),'Different teams')
    print('Certificate SHA256', hashlib.sha256(cert).hexdigest())
