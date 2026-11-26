#!/usr/bin/env node
/*
 * Re-fetch the pinned SheetJS CE bundle for `plugins/view-sheet` (task 3498).
 *
 * **Polter compiles nothing for a plugin**, so the vendored file is
 * committed. This script is the instruction for producing it, kept beside
 * the product rather than in a commit message: it downloads the tarball the
 * official CDN names, refuses anything whose sha256 is not the pinned one,
 * takes exactly one file out of it, and checks the result against the
 * vendored pin. Nothing is run from the download.
 *
 *   node tools/build-view-sheet/fetch.mjs          # verify what is there
 *   node tools/build-view-sheet/fetch.mjs --write  # replace the vendored copy
 *
 * Exit 0 when the vendored file is the pinned one (or was written and is),
 * 1 when the network, the tarball, the extraction or the hash disagrees.
 *
 * ⚠️ Writing replaces `plugins/view-sheet/page/vendor/xlsx.full.min.js`; a
 * new build means a new `source.json`, a new `BUNDLE.sha256`, and a reader
 * looking at why the version moved. This script does not do that part.
 */
import { createHash } from "node:crypto";
import { execFileSync } from "node:child_process";
import { readFileSync, writeFileSync, mkdirSync, rmSync, existsSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { tmpdir } from "node:os";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "..", "..");
const source = JSON.parse(readFileSync(join(here, "source.json"), "utf8"));
const vendored = join(root, source.vendored_file);
const pinFile = join(here, "BUNDLE.sha256");

function sha256(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

function readPin() {
  const text = readFileSync(pinFile, "utf8").trim();
  if (!/^[0-9a-f]{64}$/.test(text)) {
    throw new Error(`${pinFile}: not a sha256`);
  }
  return text;
}

function checkExisting() {
  if (!existsSync(vendored)) throw new Error(`missing: ${source.vendored_file}`);
  const bytes = readFileSync(vendored);
  const got = sha256(bytes);
  if (got !== readPin()) {
    throw new Error(
      `${source.vendored_file}: sha256 ${got}, pinned ${readPin()} -- the bundle and its pin disagree`
    );
  }
  return got;
}

async function fetchAndWrite() {
  const res = await fetch(source.url);
  if (!res.ok) throw new Error(`${source.url}: HTTP ${res.status}`);
  const bytes = Buffer.from(await res.arrayBuffer());
  const got = sha256(bytes);
  if (got !== source.tarball_sha256) {
    throw new Error(`tarball sha256 ${got}, pinned ${source.tarball_sha256} -- refusing to use it`);
  }
  const dir = join(tmpdir(), `polter-view-sheet-${process.pid}`);
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  const tgz = join(dir, "xlsx.tgz");
  writeFileSync(tgz, bytes);
  // The tarball is data: only this one named member is extracted, and the
  // path is checked afterwards rather than trusted.
  execFileSync("tar", ["xzf", tgz, "-C", dir, source.file_in_tarball], { stdio: "inherit" });
  const extracted = join(dir, source.file_in_tarball);
  const body = readFileSync(extracted);
  const hash = sha256(body);
  if (hash !== source.vendored_sha256) {
    throw new Error(`${source.file_in_tarball}: sha256 ${hash}, pinned ${source.vendored_sha256}`);
  }
  mkdirSync(dirname(vendored), { recursive: true });
  writeFileSync(vendored, body);
  rmSync(dir, { recursive: true, force: true });
  writeFileSync(pinFile, hash + "\n");
  console.log(`wrote ${source.vendored_file} (${body.length} bytes, sha256 ${hash})`);
}

try {
  if (process.argv.includes("--write")) {
    await fetchAndWrite();
  }
  const got = checkExisting();
  console.log(`ok: ${source.vendored_file} is ${source.package}@${source.version} (sha256 ${got})`);
} catch (err) {
  console.error(`FAIL: ${err.message}`);
  process.exit(1);
}
