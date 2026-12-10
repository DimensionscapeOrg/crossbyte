// Runs CrossByte's QUIC against quic-go's, in both directions, over loopback:
// what the suite's own tests cannot show, since there both ends are CrossByte
// and would share a misreading of the RFCs. The HTTP/3 cases run CrossByte's
// HTTPServer and its client against quic-go's http3.
//
// Usage: node ci/quic-interop/run.js [--end native|node|jvm|go] [--case name] [--verbose]
//
// Needs the CrossByte ends built (haxe ci/quic-interop.hxml,
// haxe ci/quic-interop-node.hxml, haxe ci/quic-interop-jvm.hxml; an end that is
// not built is left out), the quic-go peer built
//   cd ci/quic-interop/quic-go && go build -o ../../../export/quic-interop/quic-go-peer.exe .
// and openssl, for the certificates.

const path = require('path');
const fs = require('fs');
const os = require('os');
const dgram = require('dgram');
const { spawn, execFileSync } = require('child_process');

const ROOT = path.join(__dirname, '..', '..');
const OUT = path.join(ROOT, 'export', 'quic-interop');
const EXE = process.platform === 'win32' ? '.exe' : '';

const args = process.argv.slice(2);
const option = (name) => (args.includes(name) ? args[args.indexOf(name) + 1] : null);
const onlyEnd = option('--end');
const onlyCase = option('--case');
const verbose = args.includes('--verbose');

const GO = path.join(OUT, 'quic-go-peer' + EXE);
const ENDS = {
  native: { cmd: path.join(OUT, 'native', 'QuicInteropPeer' + EXE), args: [] },
  node: { cmd: process.execPath, args: [path.join(OUT, 'node', 'peer.js')] },
  jvm: { cmd: 'java', args: ['-jar', path.join(OUT, 'jvm', 'QuicInteropPeer.jar')] },
  go: { cmd: GO, args: [] },
};

if (!fs.existsSync(GO)) {
  console.error(`The quic-go peer is not built: ${GO}`);
  process.exit(2);
}

const built = Object.keys(ENDS).filter((name) => {
  const end = ENDS[name];
  return name !== 'go' && (!onlyEnd || onlyEnd === name) && fs.existsSync(end.args.length ? end.args[end.args.length - 1] : end.cmd);
});
if (built.length === 0 && onlyEnd !== 'go') {
  console.error('No CrossByte end is built.');
  process.exit(2);
}

// ----------------------------------------------------------- certificates

const DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'crossbyte-quic-interop-'));
const at = (name) => path.join(DIR, name);
const openssl = (...a) => execFileSync('openssl', a, { stdio: 'pipe' });

function certificates() {
  fs.writeFileSync(at('leaf.cnf'), 'subjectAltName=DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\nkeyUsage=digitalSignature\n');
  for (const ca of ['ca', 'other']) {
    openssl('req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes', '-days', '2', '-subj', `/CN=CrossByte interop ${ca}`,
      '-addext', 'basicConstraints=critical,CA:TRUE', '-addext', 'keyUsage=critical,keyCertSign', '-keyout', at(`${ca}.key`), '-out', at(`${ca}.pem`));
  }
  for (const [name, kind, opt] of [['ec', 'ec', 'ec_paramgen_curve:prime256v1'], ['rsa', 'rsa', 'rsa_keygen_bits:2048']]) {
    openssl('req', '-newkey', kind, '-pkeyopt', opt, '-nodes', '-subj', '/CN=localhost', '-keyout', at(`${name}.key`), '-out', at(`${name}.csr`));
    openssl('x509', '-req', '-in', at(`${name}.csr`), '-CA', at('ca.pem'), '-CAkey', at('ca.key'), '-CAcreateserial', '-days', '2', '-extfile', at('leaf.cnf'),
      '-out', at(`${name}.pem`));
  }
}

// -------------------------------------------------------------- processes

/** The stateless reset key a restarted server comes back with. */
const RESET_KEY = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f';

const children = new Set();

function start(end, extra) {
  const child = spawn(ENDS[end].cmd, ENDS[end].args.concat(extra), { stdio: ['ignore', 'pipe', 'pipe'] });
  child.output = '';
  child.stdout.on('data', (d) => (child.output += d));
  child.stderr.on('data', (d) => (child.output += d));
  child.done = new Promise((resolve) => child.on('exit', (code) => resolve(code)));
  children.add(child);
  child.done.then(() => children.delete(child));
  return child;
}

/**
 * Ends `child` at once, and what it started: on Windows `java` may be a
 * launcher, with the JVM a process of its own that outlives it.
 */
function stop(child) {
  if (child.exitCode !== null || child.signalCode !== null) return;
  if (process.platform === 'win32') {
    try {
      execFileSync('taskkill', ['/PID', String(child.pid), '/T', '/F'], { stdio: 'ignore' });
      return;
    } catch (e) {
      // Gone already.
    }
  }
  child.kill('SIGKILL');
}

/** The most one case may take. */
const CASE_LIMIT = 90000;

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/** Waits for `pattern` in what `child` has printed; null when it does not come. */
async function printed(child, pattern, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const m = pattern.exec(child.output);
    if (m) return m;
    if (child.exitCode !== null) return pattern.exec(child.output);
    await sleep(20);
  }
  return null;
}

/**
 * A UDP relay to `target` that loses `loss` of the datagrams each way and
 * holds each `delay` milliseconds. Its losses are seeded, so a run repeats.
 */
async function lossy(target, loss, delay) {
  const front = dgram.createSocket('udp4');
  const backs = new Map();
  let seed = 12345;
  const dropped = () => {
    seed = (Math.imul(seed, 1103515245) + 12345) & 0x7fffffff;
    return (seed >>> 8 & 0xffff) / 65536 < loss;
  };
  let lost = 0;
  const pass = (send) => {
    if (dropped()) lost++;
    else setTimeout(send, delay);
  };
  front.on('message', (data, from) => {
    const key = `${from.address}:${from.port}`;
    let back = backs.get(key);
    if (!back) {
      back = dgram.createSocket('udp4');
      back.on('message', (reply) => pass(() => front.send(reply, from.port, from.address)));
      backs.set(key, back);
    }
    pass(() => back.send(data, target, '127.0.0.1'));
  });
  await new Promise((resolve) => front.bind(0, '127.0.0.1', resolve));
  return {
    port: front.address().port,
    lost: () => lost,
    close: () => {
      front.close();
      backs.forEach((b) => b.close());
    },
  };
}

// ------------------------------------------------------------------ cases

// Each: the client's case, and what is different about it. `refused` is a
// pattern the client's REFUSED line must match. `closes` false leaves out the
// check that the server heard the client's close, 42 "done".
const CASES = [
  { name: 'echo' },
  { name: 'upload' },
  { name: 'download' },
  { name: 'streams' },
  { name: 'uni' },
  { name: 'datagram' },
  { name: 'reset' },
  { name: 'migrate' },
  { name: 'rsa', run: 'echo', cert: 'rsa' },
  { name: 'retry', run: 'echo', server: ['-retry'] },
  { name: 'version 2', run: 'echo', server: ['-v2'], client: ['-v2'], expect: /version 0?6b3343cf/i },
  { name: 'version negotiation', run: 'echo', server: ['-v2'], expect: /version 0?6b3343cf/i },
  { name: 'lossy upload', run: 'upload', loss: 0.03, delay: 5 },
  { name: 'lossy download', run: 'download', loss: 0.03, delay: 5 },
  // Begun by a CrossByte client; quic-go begins one itself after 100 packets,
  // which the upload and download cases see.
  { name: 'key update', only: 'ours' },
  // quic-go takes only P-384, which no CrossByte client sends a key share
  // for first: a HelloRetryRequest.
  { name: 'hello retry', run: 'echo', only: 'ours', server: ['-curve', 'p384'], expect: /group 0018/ },
  { name: 'chacha20', run: 'upload', ours: ['-suite', '1303'], suite: '1303' },
  { name: 'aes 256', run: 'upload', ours: ['-suite', '1302'], suite: '1302' },
  { name: 'lost server', run: 'await reset', restart: true, closes: false },
  // no_application_protocol, from the server.
  { name: 'wrong protocol', run: 'refused', client: ['-alpn', 'other'], refused: /transport 0x178 .*remote=true/ },
  // bad_certificate (or Go's word for a certificate it cannot trust), unknown_ca: the client's own.
  { name: 'wrong name', run: 'refused', client: ['-name', 'example.com'], refused: /transport 0x12a .*remote=false/ },
  { name: 'unknown issuer', run: 'refused', ca: 'other', refused: /transport 0x1(2a|30) .*remote=false/ },
  // HTTP/3: an HTTPServer, and the client URLLoader has.
  { name: 'h3 get', h3: true },
  { name: 'h3 head', h3: true },
  { name: 'h3 status', h3: true },
  { name: 'h3 fields', h3: true },
  { name: 'h3 pieces', h3: true },
  { name: 'h3 upload', h3: true },
  { name: 'h3 download', h3: true },
  { name: 'h3 many', h3: true },
  { name: 'h3 cancel', h3: true },
  { name: 'h3 lossy', run: 'h3 many', h3: true, loss: 0.03, delay: 5 },
];

async function runCase(serverEnd, clientEnd, c) {
  const cert = c.cert || 'ec';
  const ours = (end) => (end !== 'go' && c.ours) || [];
  const serverArgs = [c.h3 ? 'h3server' : 'server', '-cert', at(`${cert}.pem`), '-key', at(`${cert}.key`)].concat(c.server || [], ours(serverEnd),
    c.restart ? ['-reset-key', RESET_KEY] : []);
  let server = start(serverEnd, serverArgs);
  let relay = null;
  try {
    const port = await printed(server, /PORT (\d+)/, 20000);
    if (!port) return { ok: false, text: `no PORT line: ${server.output.trim()}` };
    let target = Number(port[1]);
    if (c.loss) {
      relay = await lossy(target, c.loss, c.delay);
      target = relay.port;
    }
    const started = Date.now();
    const client = start(clientEnd, [c.h3 ? 'h3client' : 'client', '-addr', `127.0.0.1:${target}`, '-ca', at(`${c.ca || 'ca'}.pem`), '-case', c.run || c.name].concat(c.client || [], ours(clientEnd)));
    if (c.restart) {
      // Gone without a word, and back on the same port with the same key.
      await printed(client, /CONNECTED/, 10000);
      stop(server);
      await server.done;
      server = start(serverEnd, serverArgs.concat(['-port', port[1]]));
    }
    const limit = setTimeout(() => stop(client), CASE_LIMIT);
    const code = await client.done;
    clearTimeout(limit);
    const took = Date.now() - started;
    const problems = [];
    if (code !== 0) problems.push(`client exited ${code}`);
    if (c.refused) {
      if (!c.refused.test((/REFUSED (.*)/.exec(client.output) || ['', ''])[1])) problems.push('not refused as expected');
    } else {
      const own = serverEnd !== 'go' ? server.output : client.output;
      if (c.suite && !own.includes(`suite ${c.suite}`)) problems.push(`not suite ${c.suite}`);
      if (c.expect && !c.expect.test(client.output)) problems.push(`the client's output does not match ${c.expect}`);
      if (c.closes !== false && !c.h3 && !(await printed(server, /CLOSED application 42 "done" remote=true/, 5000))) problems.push('the server did not hear the close');
    }
    const text = `${took} ms${relay ? `, ${relay.lost()} lost` : ''}`;
    const detail = `client: ${client.output.trim().replace(/\s+/g, ' ')} | server: ${server.output.trim().replace(/\s+/g, ' ')}`;
    return { ok: problems.length === 0, text: problems.length ? `${text}; ${problems.join('; ')}; ${detail}` : verbose ? `${text}; ${detail}` : text };
  } finally {
    if (relay) relay.close();
    stop(server);
    await server.done;
  }
}

(async () => {
  certificates();
  const pairs = [];
  // quic-go against itself first: if that fails, the harness is at fault.
  if (!onlyEnd || onlyEnd === 'go') pairs.push(['go', 'go']);
  for (const end of built) {
    pairs.push([end, 'go']);
    pairs.push(['go', end]);
  }
  let failed = 0;
  let total = 0;
  for (const [s, c] of pairs) {
    for (const test of CASES) {
      if (onlyCase && test.name !== onlyCase) continue;
      // A case only a CrossByte client can run, or that is about its options.
      if (test.only === 'ours' && c === 'go') continue;
      if (test.ours && s === 'go' && c === 'go') continue;
      total++;
      const result = await runCase(s, c, test);
      if (!result.ok) failed++;
      console.log(`${result.ok ? 'ok  ' : 'FAIL'} ${s} server, ${c} client: ${test.name}: ${result.text}`);
    }
  }
  console.log(`quic-interop: ${total - failed} of ${total} passed`);
  fs.rmSync(DIR, { recursive: true, force: true });
  process.exit(failed === 0 && total > 0 ? 0 : 1);
})().catch((e) => {
  console.error(e);
  children.forEach(stop);
  process.exit(1);
});
