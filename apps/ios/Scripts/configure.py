"""Inject Firebase configuration and OAuth callback into the unsigned device IPA before signing."""
import sys, plistlib, zipfile, pathlib
source, config, target = map(pathlib.Path, sys.argv[1:])
assert source.resolve() != target.resolve()
raw = config.read_bytes()
options = plistlib.loads(raw)
scheme = options['REVERSED_CLIENT_ID']
assert scheme == '.'.join(reversed(options['CLIENT_ID'].split('.')))
assert options['GOOGLE_APP_ID'] and options['API_KEY']
root = 'Payload/iDrug.app/'
with zipfile.ZipFile(source) as ipa:
    meta = plistlib.loads(ipa.read(root+'Info.plist'))
    assert meta['CFBundleIdentifier'] == options['BUNDLE_ID'] == 'pw.idrug.connections'
    assert meta['CFBundleShortVersionString'] == '0.3.0'
    assert plistlib.loads(ipa.read(root+'PlugIns/PacketTunnel.appex/Info.plist'))['CFBundleIdentifier'] == options['BUNDLE_ID']+'.PacketTunnel'
    assert root+'_CodeSignature/CodeResources' not in ipa.namelist()
    assert root+config.name not in ipa.namelist()
    meta['CFBundleURLTypes'].append(dict(CFBundleURLName='GoogleSignIn',CFBundleURLSchemes=[scheme]))
    meta['GIDClientID'] = options['CLIENT_ID']
    with zipfile.ZipFile(target,'w',zipfile.ZIP_DEFLATED) as out:
        for entry in ipa.infolist():
            content = ipa.read(entry)
            if entry.filename == root+'Info.plist':
                content = plistlib.dumps(meta,fmt=plistlib.FMT_BINARY)
            out.writestr(entry,content)
        out.writestr(root+'GoogleService-Info.plist',raw)
with zipfile.ZipFile(target) as ipa:
    assert ipa.testzip() is None
    assert ipa.read(root+'GoogleService-Info.plist') == raw
