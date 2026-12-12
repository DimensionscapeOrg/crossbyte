// Fetches the Java libraries ci/java-libs.txt lists into export/java-libs,
// each from Maven Central, and refuses one whose SHA-256 is not the listed one.
//
//   node ci/java-libs.js
//
// A jar already there with the right hash is kept, so a second run, or a run
// after CI restored the folder from its cache, downloads nothing.

const fs = require("fs");
const path = require("path");
const https = require("https");
const crypto = require("crypto");

const ROOT = path.resolve(__dirname, "..");
const OUT = path.join(ROOT, "export", "java-libs");
const CENTRAL = "https://repo1.maven.org/maven2";

function libraries() {
  return fs
    .readFileSync(path.join(__dirname, "java-libs.txt"), "utf8")
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line !== "" && !line.startsWith("#"))
    .map((line) => {
      const [name, coordinates, sha256] = line.split(/\s+/);
      const [group, artifact, version] = coordinates.split(":");
      return { name, group, artifact, version, sha256 };
    });
}

function hashOf(file) {
  return crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex");
}

function fetch(url, redirects = 5) {
  return new Promise((resolve, reject) => {
    https
      .get(url, (response) => {
        if (response.statusCode >= 300 && response.statusCode < 400 && response.headers.location && redirects > 0) {
          response.resume();
          resolve(fetch(new URL(response.headers.location, url).toString(), redirects - 1));
          return;
        }

        if (response.statusCode !== 200) {
          response.resume();
          reject(new Error(`${url}: HTTP ${response.statusCode}`));
          return;
        }

        const chunks = [];
        response.on("data", (chunk) => chunks.push(chunk));
        response.on("end", () => resolve(Buffer.concat(chunks)));
        response.on("error", reject);
      })
      .on("error", reject);
  });
}

async function main() {
  fs.mkdirSync(OUT, { recursive: true });

  for (const lib of libraries()) {
    const file = path.join(OUT, `${lib.name}.jar`);

    if (fs.existsSync(file) && hashOf(file) === lib.sha256) {
      console.log(`${lib.name}: kept (${lib.version})`);
      continue;
    }

    const url = `${CENTRAL}/${lib.group.replace(/\./g, "/")}/${lib.artifact}/${lib.version}/${lib.artifact}-${lib.version}.jar`;
    const bytes = await fetch(url);
    const sha256 = crypto.createHash("sha256").update(bytes).digest("hex");

    if (sha256 !== lib.sha256) {
      throw new Error(`${lib.name}: ${url} has SHA-256 ${sha256}, not the ${lib.sha256} ci/java-libs.txt lists`);
    }

    fs.writeFileSync(file, bytes);
    console.log(`${lib.name}: fetched ${lib.version} (${bytes.length} bytes)`);
  }
}

main().catch((error) => {
  console.error(error.message);
  process.exit(1);
});
