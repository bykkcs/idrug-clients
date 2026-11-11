// Reproducible, narrowly featured cores: official pinned source + reviewed
// dependency locks. This never installs, starts a tunnel, or publishes a build.
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const { createHash } = require('node:crypto');
const root = path.resolve(__dirname, '..');
const targets = {
  xray: { repo: 'https://github.com/XTLS/Xray-core.git', tag: 'v26.9.30', commit: 'b26a91de4f3294e26a0ad0a970b81a386a41f789', version: '26.9.30', file: 'xray.exe', entry: './main',
    flags: ['-ldflags', '-s -w -buildid= -X github.com/xtls/xray-core/core.build=idrug-hardened-b26a91d'] },
  singBox: { repo: 'https://github.com/SagerNet/sing-box.git', tag: 'v1.14.2', commit: 'af6e64c3b69e6132ebaee0e1a3d24e93903f6709', version: '1.14.2', file: 'sing-box.exe', entry: './cmd/sing-box',
    flags: ['-tags', 'with_gvisor,badlinkname,tfogo_checklinkname0', '-ldflags', '-s -w -buildid= -checklinkname=0 -X github.com/sagernet/sing-box/constant.Version=1.14.2'] },
};
const args = process.argv.slice(2);
if (args.some(arg => arg.startsWith('--') && arg !== '--verify-only')) throw Error('Unsupported build option');
const requested = args.find(arg => !arg.startsWith('--'));
const verifyOnly = args.includes('--verify-only');
if (requested && !targets[requested]) throw Error('Choose xray or singBox');
const work = fs.mkdtempSync(path.join(os.tmpdir(), 'idrug-hardened-cores-'));
const env = { ...process.env, GOTOOLCHAIN: 'go1.27.1', GOOS: 'windows', GOARCH: 'amd64', GOAMD64: 'v1', CGO_ENABLED: '0' };
try {
  for (const [name, target] of Object.entries(targets)) {
    if (requested && requested !== name) continue;
    const source = path.join(work, name);
    execFileSync('git', ['clone', '--depth', '1', '--branch', target.tag, target.repo, source], { stdio: 'inherit' });
    const commit = execFileSync('git', ['rev-parse', 'HEAD'], { cwd: source, encoding: 'utf8' }).trim();
    if (commit !== target.commit) throw Error(`${name}: upstream tag no longer matches the reviewed commit`);
    for (const file of ['go.mod', 'go.sum']) fs.copyFileSync(path.join(root, 'native/core-locks', name, file), path.join(source, file));
    execFileSync('go', ['mod', 'download'], { cwd: source, env, stdio: 'inherit' });
    execFileSync('go', ['mod', 'verify'], { cwd: source, env, stdio: 'inherit' });
    const output = path.join(work, target.file);
    execFileSync('go', ['build', '-mod=readonly', '-trimpath', '-buildvcs=false', ...target.flags, '-o', output, target.entry], { cwd: source, env, stdio: 'inherit' });
    const digest = createHash('sha256').update(fs.readFileSync(output)).digest('hex');
    const manifestPath = path.join(root, 'resources/bin/win/manifest.json');
    const manifest = JSON.parse(fs.readFileSync(manifestPath));
    if (manifest[name]?.sha256 !== digest) throw Error(`${name}: reproducibility mismatch (${digest}); review before replacing the pinned binary`);
    if (!verifyOnly) fs.copyFileSync(output, path.join(root, 'resources/bin/win', target.file));
    console.log(`${name} ${target.version}: reproduced SHA-256 ${digest}`);
  }
} finally { fs.rmSync(work, { recursive: true, force: true }); } // Only our mkdtemp.
