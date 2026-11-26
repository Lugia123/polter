#!/usr/bin/env node
/*
 * Re-fetch the pinned docx-preview and JSZip bundles for `plugins/view-doc`
 * (task 3498).
 *
 * **Polter compiles nothing for a plugin**, so the two vendored files are
 * committed. This is the instruction for producing them: download each
 * official npm tarball, refuse a sha256 that is not the pinned one, extract
 * exactly one named member, and check it against the vendored pin. Nothing
 * from a download is run.
 *
 *   node tools/build-view-doc/fetch.mjs          # verify what is there
 *   node tools/build-view-doc/fetch.mjs --write  # replace the vendored copies
 *
 * Exit 0 when both vendored files are the pinned ones (or were written and
 * are), 1 when the network, a tarball, an extraction or a hash disagrees.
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

function sha256(bytes) {
  return createHash("sha256").update(bytes).digest("hex");
}

function check(item) {
  const vendored = join(root, item.vendored_file);
  if (!existsSync(vendored)) throw new Error(`missing: ${item.vendored_file}`);
  const got = sha256(readFileSync(vendored));
  if (got !== item.vendored_sha256) {
    throw new Error(`${item.vendored_file}: sha256 ${got}, pinned ${item.vendored_sha256}`);
  }
  return got;
}

async function fetchOne(item) {
  const res = await fetch(item.url);
  if (!res.ok) throw new Error(`${item.url}: HTTP ${res.status}`);
  const bytes = Buffer.from(await res.arrayBuffer());
  const got = sha256(bytes);
  if (got !== item.tarball_sha256) {
    throw new Error(`${item.url}: tarball sha256 ${got}, pinned ${item.tarball_sha256} -- refusing to use it`);
  }
  const dir = join(tmpdir(), `polter-view-doc-${process.pid}-${item.package}`);
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true });
  const tgz = join(dir, "pkg.tgz");
  writeFileSync(tgz, bytes);
  execFileSync("tar", ["xzf", tgz, "-C", dir, item.file_in_tarball], { stdio: "inherit" });
  const body = readFileSync(join(dir, item.file_in_tarball));
  const hash = sha256(body);
  if (hash !== item.vendored_sha256) {
    throw new Error(`${item.file_in_tarball}: sha256 ${hash}, pinned ${item.vendored_sha256}`);
  }
  mkdirSync(dirname(join(root, item.vendored_file)), { recursive: true });
  writeFileSync(join(root, item.vendored_file), body);
  rmSync(dir, { recursive: true, force: true });
  console.log(`wrote ${item.vendored_file} (${body.length} bytes, sha256 ${hash})`);
}

try {
  if (process.argv.includes("--write")) {
    for (const item of source.files) await fetchOne(item);
  }
  const lines = source.files.map((item) => `${check(item)}  ${item.vendored_file}`);
  writeFileSync(join(here, "BUNDLE.sha256"), lines.join("\n") + "\n");
  for (const line of lines) console.log(`ok: ${line}`);
} catch (err) {
  console.error(`FAIL: ${err.message}`);
  process.exit(1);
}
