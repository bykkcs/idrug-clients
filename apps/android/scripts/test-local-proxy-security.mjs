// Host integration against the pinned Xray executable. All traffic stays on loopback.
// Usage: node scripts/test-local-proxy-security.mjs /path/to/xray
import net from 'node:net';
import dgram from 'node:dgram';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import assert from 'node:assert/strict';

const sockets = new Set();
const servers = [];
const datagrams = [];
let core;
const user = 'local-integration-user';
const password = 'local-integration-password';
const delay = ms => new Promise(resolve => setTimeout(resolve, ms));
async function listen(server) {
  servers.push(server); server.listen(0, '127.0.0.1'); await once(server, 'listening');
  return server.address().port;
}
async function reserve() {
  const s = net.createServer(); const port = await listen(s);
  await new Promise(resolve => s.close(resolve)); return port;
}
async function connect(port) {
  const s = net.connect(port, '127.0.0.1'); sockets.add(s);
  s.setTimeout(3000, () => s.destroy(new Error('integration socket timeout')));
  await once(s, 'connect'); return s;
}
function reader(socket) {
  const iterator = socket[Symbol.asyncIterator](); let buffered = Buffer.alloc(0);
  return async n => {
    while (buffered.length < n) {
      const chunk = await iterator.next();
      if (chunk.done) throw new Error('unexpected EOF');
      buffered = Buffer.concat([buffered, chunk.value]);
    }
    const out = buffered.subarray(0, n); buffered = buffered.subarray(n); return out;
  };
}
function command(cmd, port) {
  return Buffer.from([5, cmd, 0, 1, 127, 0, 0, 1, port >> 8, port & 255]);
}
async function authenticate(port, pass = password) {
  const socket = await connect(port); const read = reader(socket);
  socket.write(Buffer.from([5, 1, 2])); assert.deepEqual(await read(2), Buffer.from([5, 2]));
  socket.write(Buffer.concat([Buffer.from([1, user.length]), Buffer.from(user), Buffer.from([pass.length]), Buffer.from(pass)]));
  const response = await read(2);
  return {socket, read, response};
}
async function bindUdp() {
  const socket = dgram.createSocket('udp4'); datagrams.push(socket);
  socket.bind(0, '127.0.0.1'); await once(socket, 'listening'); return socket;
}
try {
  const echoPort = await listen(net.createServer(socket => {
    sockets.add(socket); socket.on('error', () => {}); socket.pipe(socket);
  }));
  const socksPort = await reserve(), healthPort = await reserve();
  const udpEcho = await bindUdp();
  let echoPackets = 0;
  udpEcho.on('message', (data, peer) => { echoPackets++; udpEcho.send(data, peer.port, peer.address); });
  const settings = udp => ({auth: 'password', accounts: [{user, pass: password}], udp});
  const config = {
    log: {loglevel: 'none'},
    inbounds: [
      {tag:'app', listen:'127.0.0.1', port:socksPort, protocol:'socks', settings:settings(true)},
      {tag:'health', listen:'127.0.0.1', port:healthPort, protocol:'socks', settings:settings(false)}
    ], outbounds:[{tag:'proxy', protocol:'freedom'}]
  };
  core = spawn(process.argv[2], ['run', '-c', 'stdin:', '-format', 'json'], {stdio:['pipe','ignore','pipe']});
  let coreError = ''; core.stderr.on('data', data => { coreError += data; });
  core.stdin.end(JSON.stringify(config));
  let ready = false;
  for (let attempt = 0; attempt < 100; attempt++) {
    if (core.exitCode !== null) throw new Error(`Xray exited: ${coreError.slice(0, 500)}`);
    try { const socket = await connect(socksPort); socket.destroy(); ready = true; break; }
    catch { await delay(30); }
  }
  assert(ready);
  for (const port of [socksPort, healthPort]) {
    const noauth = await connect(port); const read = reader(noauth);
    noauth.write(Buffer.from([5,1,0]));
    assert.deepEqual(await read(2), Buffer.from([5,255])); noauth.destroy();
    const wrong = await authenticate(port, 'wrong');
    assert.notEqual(wrong.response[1], 0); wrong.socket.destroy();
    const auth = await authenticate(port); assert.equal(auth.response[1], 0);
    auth.socket.write(command(1, echoPort)); assert.equal((await auth.read(10))[1], 0);
    auth.socket.write('tcp-ok'); assert.equal((await auth.read(6)).toString(), 'tcp-ok'); auth.socket.destroy();
  }
  console.log('PASS both SOCKS inbounds reject no-auth/wrong passwords; authorized TCP is byte-exact');
  for (const authorized of [false, true]) {
    const socket = await connect(healthPort); const read = reader(socket);
    const header = authorized ? `Proxy-Authorization: Basic ${Buffer.from(`${user}:${password}`).toString('base64')}\r\n` : '';
    socket.write(`CONNECT 127.0.0.1:${echoPort} HTTP/1.1\r\nHost: 127.0.0.1:${echoPort}\r\n${header}\r\n`);
    let response = '';
    while (!response.endsWith('\r\n\r\n')) response += (await read(1)).toString();
    assert.match(response, authorized ? /^HTTP\/1\.[01] 200 / : /^HTTP\/1\.[01] 407 /);
    if (authorized) { socket.write('health'); assert.equal((await read(6)).toString(), 'health'); }
    socket.destroy();
  }
  console.log('PASS health HTTP CONNECT requires scoped credentials and preserves tunnel bytes');

  const client = await bindUdp(), attacker = await bindUdp();
  const auth = await authenticate(socksPort); assert.equal(auth.response[1], 0);
  auth.socket.write(command(3, client.address().port));
  const association = await auth.read(10); assert.equal(association[1], 0);
  const relayPort = association.readUInt16BE(8);
  const payload = Buffer.concat([Buffer.from([0,0,0,1,127,0,0,1,
    udpEcho.address().port >> 8, udpEcho.address().port & 255]), Buffer.from('udp-ok')]);
  attacker.send(payload, relayPort, '127.0.0.1');
  await delay(150); assert.equal(echoPackets, 0, 'foreign source reached relay');
  const reply = once(client, 'message'); client.send(payload, relayPort, '127.0.0.1');
  const [data] = await Promise.race([reply, delay(3000).then(() => { throw new Error('UDP timed out'); })]);
  assert.equal(data.subarray(10).toString(), 'udp-ok'); assert.equal(echoPackets, 1);
  auth.socket.destroy();
  const health = await authenticate(healthPort); health.socket.write(command(3, client.address().port));
  assert.notEqual((await health.read(10))[1], 0); health.socket.destroy();
  console.log('PASS authenticated UDP rejects a racing foreign source; health UDP is disabled');
} finally {
  for (const socket of sockets) socket.destroy();
  for (const socket of datagrams) socket.close();
  for (const server of servers) if (server.listening) server.close();
  if (core && core.exitCode === null) core.kill('SIGTERM');
}
