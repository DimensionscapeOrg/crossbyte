// Runs Chrome against CrossByte's HTTP/3 server: the client that will meet it
// most, and one whose QPACK encoder fills a dynamic table, which quic-go's
// does not.
//
// Usage: node ci/quic-interop/chrome.js [--end native|node|jvm] [--verbose]
//
// Needs puppeteer, openssl, and the CrossByte ends built, as run.js says; an
// end that is not built is left out.

const path = require('path');
const fs = require('fs');
const os = require('os');
const crypto = require('crypto');
const { spawn, execFileSync } = require('child_process');

const OUT = path.join(__dirname, '..', '..', 'export', 'quic-interop');
const EXE = process.platform === 'win32' ? '.exe' : '';
const args = process.argv.slice(2);
const onlyEnd = args.includes('--end') ? args[args.indexOf('--end') + 1] : null;
const verbose = args.includes('--verbose');

let puppeteer;
try {
  puppeteer = require('puppeteer');
} catch (_) {
  console.error('puppeteer is not installed. Run: npm install --no-save puppeteer');
  process.exit(2);
}

const ENDS = {
  native: { cmd: path.join(OUT, 'native', 'QuicInteropPeer' + EXE), args: [] },
  node: { cmd: process.execPath, args: [path.join(OUT, 'node', 'peer.js')] },
  jvm: { cmd: 'java', args: ['-jar', path.join(OUT, 'jvm', 'QuicInteropPeer.jar')] },
};
const built = Object.keys(ENDS).filter((name) => {
  const end = ENDS[name];
  return (!onlyEnd || onlyEnd === name) && fs.existsSync(end.args.length ? end.args[end.args.length - 1] : end.cmd);
});
if (built.length === 0) {
  console.error('No CrossByte end is built.');
  process.exit(2);
}

const DIR = fs.mkdtempSync(path.join(os.tmpdir(), 'crossbyte-h3-chrome-'));
const at = (name) => path.join(DIR, name);

/** A certificate for localhost, and the pin that has Chrome accept it. */
function certificate() {
  execFileSync('openssl', ['req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:prime256v1', '-nodes', '-days', '10', '-subj', '/CN=localhost',
    '-addext', 'subjectAltName=DNS:localhost,IP:127.0.0.1', '-keyout', at('key.pem'), '-out', at('cert.pem')], { stdio: 'pipe' });
  const spki = new crypto.X509Certificate(fs.readFileSync(at('cert.pem'))).publicKey.export({ type: 'spki', format: 'der' });
  return crypto.createHash('sha256').update(spki).digest('base64');
}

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

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function printed(child, pattern, timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    const m = pattern.exec(child.output);
    if (m) return m;
    await sleep(20);
  }
  throw new Error(`the server never printed ${pattern}: ${child.output}`);
}

const launch = (extra) => puppeteer.launch({
  headless: true,
  args: ['--no-sandbox', '--enable-quic', '--host-resolver-rules=MAP localhost 127.0.0.1'].concat(extra),
});

// Each runs in the page, on the server's own origin, and answers what went
// wrong, or nothing.
const CASES = {
  fetch: async () => {
    const r = await fetch('/hello?a=1&b=2', { headers: { 'X-Test': 'from Chrome' } });
    const got = [r.status, r.headers.get('x-method'), r.headers.get('x-query'), r.headers.get('x-field'), r.headers.get('x-proto'), await r.text()].join(' ');
    return got === '200 GET a=1&b=2 from Chrome HTTP/3 hello\n' ? null : got;
  },
  upload: async () => {
    const data = new Uint8Array(3000000).map((_, i) => (i * 31 + (i >> 8)) & 0xff);
    const back = new Uint8Array(await (await fetch('/echo', { method: 'POST', body: data })).arrayBuffer());
    return back.length === data.length && back.every((b, i) => b === data[i]) ? null : `${back.length} bytes back`;
  },
  download: async () => {
    const got = new Uint8Array(await (await fetch('/bytes/5000000')).arrayBuffer());
    return got.length === 5000000 && got.every((b, i) => b === ((i * 31 + 5 + (i >> 8)) & 0xff)) ? null : `${got.length} bytes`;
  },
  many: async () => {
    const all = await Promise.all(Array.from({ length: 200 }, (_, i) => fetch(i % 2 ? '/bytes/20000' : '/echo', i % 2 ? {} : { method: 'POST', body: 'x'.repeat(5000) })
      .then((r) => r.arrayBuffer()).then((b) => b.byteLength)));
    return all.every((n, i) => n === (i % 2 ? 20000 : 5000)) ? null : all.join(' ');
  },
  // The same forty fields again and again: what a dynamic table is for.
  fields: async () => {
    const headers = {};
    for (let i = 0; i < 40; i++) headers['X-Many-' + i] = 'the value of field ' + i;
    for (let i = 0; i < 20; i++) {
      headers['X-Many-0'] = 'request ' + i;
      const n = await (await fetch('/count', { headers })).text();
      if (n !== '40') return `the server counted ${n} in request ${i}`;
    }
    const r = await fetch('/fields');
    for (let i = 0; i < 100; i++) if (r.headers.get('X-Many-' + i) !== 'the value of field ' + i) return `field ${i} is ${r.headers.get('X-Many-' + i)}`;
    return null;
  },
  pieces: async () => {
    const reader = (await fetch('/pieces')).body.getReader();
    const arrivals = [];
    for (;;) {
      const { done, value } = await reader.read();
      if (done) break;
      arrivals.push(new TextDecoder().decode(value));
    }
    if (arrivals.join('') !== 'piece 0\npiece 1\npiece 2\npiece 3\npiece 4\n') return arrivals.join('');
    return arrivals.length > 1 ? null : 'it all came at once';
  },
  cancel: async () => {
    for (let i = 0; i < 5; i++) {
      const abort = new AbortController();
      const r = await fetch('/bytes/20000000', { signal: abort.signal });
      await r.body.getReader().read();
      abort.abort();
    }
    return (await (await fetch('/hello')).text()) === 'hello\n' ? null : 'the connection was lost';
  },
  missing: async () => {
    const r = await fetch('/no-such-thing');
    return r.status === 404 ? null : `status ${r.status}`;
  },
};

async function runEnd(end, pin) {
  const child = spawn(ENDS[end].cmd, ENDS[end].args.concat(['h3server', '-cert', at('cert.pem'), '-key', at('key.pem')]), { stdio: ['ignore', 'pipe', 'pipe'] });
  child.output = '';
  child.stdout.on('data', (d) => (child.output += d));
  child.stderr.on('data', (d) => (child.output += d));
  let failed = 0;
  const report = (name, wrong) => {
    if (wrong) failed++;
    console.log(`${wrong ? 'FAIL' : 'ok  '} ${end} server, Chrome: ${name}${wrong ? ': ' + wrong : ''}`);
  };
  try {
    const port = (await printed(child, /PORT (\d+)/, 20000))[1];
    const tcp = (await printed(child, /TCP (\d+)/, 20000))[1];
    const trust = `--ignore-certificate-errors-spki-list=${pin}`;

    let browser = await launch([trust, `--origin-to-force-quic-on=localhost:${port}`]);
    try {
      const page = await browser.newPage();
      const response = await page.goto(`https://localhost:${port}/hello`, { waitUntil: 'load', timeout: 20000 });
      const spoke = await page.evaluate(() => performance.getEntriesByType('navigation')[0].nextHopProtocol);
      report('page', response.status() === 200 && spoke === 'h3' ? null : `status ${response.status()}, over ${spoke}`);
      for (const name of Object.keys(CASES)) {
        const started = Date.now();
        const wrong = await Promise.race([
          page.evaluate(CASES[name]).catch((e) => e.message),
          sleep(30000).then(() => 'it did not end'),
        ]);
        report(verbose ? `${name} (${Date.now() - started} ms)` : name, wrong);
      }
      const others = await page.evaluate(() => performance.getEntriesByType('resource').map((e) => e.nextHopProtocol).filter((p) => p !== 'h3'));
      report('all of it over h3', others.length ? others.join(' ') : null);
    } finally {
      await browser.close();
    }

    // And with nothing forced: the page comes over TCP, and its Alt-Svc
    // moves Chrome to HTTP/3. Over QUIC, Chrome takes a certificate of no
    // authority it knows only from a host it was told to force it on, so it
    // is told of a port nothing is on.
    browser = await launch([trust, '--origin-to-force-quic-on=localhost:1']);
    try {
      const page = await browser.newPage();
      await page.goto(`https://localhost:${tcp}/hello`, { waitUntil: 'load', timeout: 20000 });
      const first = await page.evaluate(() => performance.getEntriesByType('navigation')[0].nextHopProtocol);
      let moved = null;
      for (let i = 0; i < 20 && moved !== 'h3'; i++) {
        await sleep(200);
        moved = await page.evaluate(async (n) => {
          await (await fetch('/hello?' + n)).text();
          const all = performance.getEntriesByType('resource');
          return all[all.length - 1].nextHopProtocol;
        }, i);
      }
      report('Alt-Svc', first !== 'h3' && moved === 'h3' ? null : `first ${first}, then ${moved}`);
    } finally {
      await browser.close();
    }
  } catch (e) {
    report('it ran', e.message);
  } finally {
    stop(child);
    if (failed && verbose) console.log(child.output);
  }
  return failed;
}

(async () => {
  const pin = certificate();
  let failed = 0;
  for (const end of built) failed += await runEnd(end, pin);
  fs.rmSync(DIR, { recursive: true, force: true });
  process.exit(failed === 0 ? 0 : 1);
})().catch((e) => {
  console.error(e);
  process.exit(1);
});
