#!/usr/bin/env python3
"""Stage existing native Windows release outputs; never installs or deploys."""
from pathlib import Path
import argparse,hashlib,json,os,shutil,subprocess,zipfile,tomllib
root=Path(__file__).resolve().parents[1]
p=argparse.ArgumentParser();p.add_argument('--cores-dir',type=Path,default=Path('/home/bykk/projects/idrug-connections-pc/resources/bin/win'));p.add_argument('--export',type=Path,default=Path('/mnt/c/Users/bykk/Downloads'));args=p.parse_args()
version=tomllib.loads((root/'Cargo.toml').read_text())['workspace']['package']['version'];dist=root/'dist';stage=dist/f'iDRUG-{version}-windows-x64';stage.mkdir(parents=True,exist_ok=True)
for name in ['idrug-desktop.exe','idrug-runtime.exe']:
 source=root/'target-core/x86_64-pc-windows-gnu/release'/name
 if not source.is_file():raise SystemExit(f'Missing release build: {name}')
 shutil.copy2(source,stage/name)
 strip=root/'toolchains/mingw/usr/bin/x86_64-w64-mingw32-strip'
 if strip.is_file():subprocess.run([str(strip),'--strip-unneeded',str(stage/name)],check=True)
manifest=json.loads((root/'resources/windows-cores.json').read_text());(stage/'cores').mkdir(exist_ok=True)
for name,key in [('xray.exe',manifest['xray']['sha256']),('sing-box.exe',manifest['singBox']['sha256']),('idrug-probe.exe',manifest['probeSha256']),('wintun.dll',manifest['wintunSha256']),('geoip.dat',manifest['geoipSha256']),('geosite.dat',manifest['geositeSha256'])]:
 source=args.cores_dir/name
 if hashlib.sha256(source.read_bytes()).hexdigest()!=key:raise SystemExit(f'Pinned core integrity mismatch: {name}')
 shutil.copy2(source,stage/'cores'/name)
shutil.copytree(root/'resources/licenses',stage/'licenses',dirs_exist_ok=True);shutil.copy2(root/'packaging/RUNNING.md',stage/'RUNNING.md');(stage/'native-install.marker').write_text(version)
zip_path=dist/f'iDRUG-{version}-windows-x64-test.zip'
with zipfile.ZipFile(zip_path,'w',zipfile.ZIP_DEFLATED,compresslevel=6)as z:
 for file in sorted(stage.rglob('*')):
  if file.is_file():z.write(file,file.relative_to(stage.parent))
setup=dist/f'iDRUG-Setup-{version}.exe';nsis=root/'toolchains/nsis/usr/bin/makensis';env=dict(os.environ,NSISDIR=str(root/'toolchains/nsis/usr/share/nsis'))
r=subprocess.run([str(nsis),'-V2',f'-DVERSION={version}',f'-DSTAGE={stage}',f'-DOUTPUT={setup}',str(root/'packaging/installer.nsi')],env=env,capture_output=True,text=True)
(root/'reports/windows-installer-build.txt').write_text(r.stdout+'\n'+r.stderr)
if r.returncode:print(r.stdout,r.stderr);raise SystemExit(r.returncode)
# Backward-compatibility copy
shutil.copy2(setup, dist/f'iDRUG-Rust-Setup-{version}.exe')
shutil.copy2(zip_path, dist/f'iDRUG-Rust-{version}-windows-x64-test.zip')
args.export.mkdir(parents=True,exist_ok=True);artifacts=[]
for file in [zip_path,setup]:
 target=args.export/file.name;shutil.copy2(file,target);artifacts.append({'path':str(target),'bytes':target.stat().st_size,'sha256':hashlib.sha256(target.read_bytes()).hexdigest()})
(root/'reports/windows-package-current.json').write_text(json.dumps({'version':version,'status':'test_build_tun_unverified','artifacts':artifacts},indent=2));print(json.dumps(artifacts,indent=2))
