#!/usr/bin/env node
/*
 * `view-doc`'s local Blob/FileReader, tested under Node (task 3498 / #3502).
 *
 * Run: node --test tools/doc-preview/local-blob.test.cjs
 *
 * The shim exists because the host's plugin-page content rule list makes
 * WebKit's own Blob/FileReader reads fail (`NotReadableError: The I/O read
 * operation failed.`), and docx-preview reads every embedded picture through
 * one. The rule this file locks down:
 *
 *   **the bytes are already here, so reading them back needs no URL at all**
 *   -- an ArrayBuffer or a `data:` URL, never a `blob:` URL, never a request.
 *
 * `install()` is also tested against a fake scope, because the page relies on
 * the vendor scripts finding the replacement already in place.
 *
 * Floors (measured 2026-11-27):
 *   - break the `data:` prefix -> the data-URL test reds;
 *   - ignore `end` in `slice` -> the slice test reds;
 *   - stop installing `FileReader` in `install` -> the install test reds;
 *   - break the base64 chunking -> the base64/round-trip test reds.
 */
"use strict";

const test = require("node:test");
const assert = require("node:assert");
const path = require("node:path");
const fs = require("node:fs");

const SHIM = require(path.join(__dirname, "..", "..", "plugins", "view-doc", "page", "local-blob.js"));
const SHIM_PATH = path.join(__dirname, "..", "..", "plugins", "view-doc", "page", "local-blob.js");

function bytesOf(b64) { return new Uint8Array(Buffer.from(b64, "base64")); }

test("a local Blob holds the bytes, reports size and type, and reads them back", async () => {
  const source = new Uint8Array([0, 1, 2, 250, 255]);
  const blob = new SHIM.LocalBlob([source], { type: "image/png" });
  assert.strictEqual(blob.size, 5);
  assert.strictEqual(blob.type, "image/png");
  assert.deepStrictEqual(new Uint8Array(await blob.arrayBuffer()), source);
  assert.strictEqual(await blob.text(), "\u0000\u0001\u0002��");
  assert.strictEqual(await new SHIM.LocalBlob(["héllo"]).text(), "héllo");
});

test("slice respects both ends and keeps the type", () => {
  const blob = new SHIM.LocalBlob([new Uint8Array([10, 20, 30, 40])], { type: "image/x" });
  assert.deepStrictEqual(Array.from(blob.slice(1, 3)._bytes), [20, 30]);
  assert.strictEqual(blob.slice(1, 3).type, "image/x");
  assert.deepStrictEqual(Array.from(blob.slice(-2)._bytes), [30, 40]);
  assert.deepStrictEqual(Array.from(blob.slice(99)._bytes), []);
});

test("a FileReader gives a data URL, never a blob URL", async () => {
  const source = new Uint8Array([137, 80, 78, 71]);
  const reader = new SHIM.LocalFileReader();
  const events = [];
  reader.onload = () => events.push("load");
  reader.onloadend = () => events.push("loadend");
  reader.readAsDataURL(new SHIM.LocalBlob([source], { type: "image/png" }));
  await new Promise((resolve) => setTimeout(resolve, 5));
  assert.deepStrictEqual(events, ["load", "loadend"]);
  assert.ok(reader.result.startsWith("data:image/png;base64,"), reader.result);
  const b64 = reader.result.slice("data:image/png;base64,".length);
  assert.deepStrictEqual(Array.from(bytesOf(b64)), Array.from(source));
});

test("a FileReader gives the same bytes as an ArrayBuffer, and reports errors", async () => {
  const source = new Uint8Array([9, 8, 7]);
  const reader = new SHIM.LocalFileReader();
  reader.readAsArrayBuffer(new SHIM.LocalBlob([source]));
  await new Promise((resolve) => setTimeout(resolve, 5));
  assert.deepStrictEqual(new Uint8Array(reader.result), source);

  const bad = new SHIM.LocalFileReader();
  let errored = false;
  bad.onerror = () => { errored = true; };
  bad.readAsArrayBuffer({ not: "a local blob" });
  await new Promise((resolve) => setTimeout(resolve, 5));
  assert.strictEqual(errored, true);
  assert.ok(bad.error);
});

test("install replaces Blob, FileReader and createObjectURL in the page's scope only", () => {
  const calls = [];
  const scope = {
    URL: {
      createObjectURL: () => "native-url",
      revokeObjectURL: () => calls.push("revoke"),
    },
  };
  assert.strictEqual(SHIM.install(scope), true);
  assert.strictEqual(scope.Blob, SHIM.LocalBlob);
  assert.strictEqual(scope.FileReader, SHIM.LocalFileReader);
  const url = scope.URL.createObjectURL(new scope.Blob([new Uint8Array([1, 2])], { type: "image/png" }));
  assert.ok(url.startsWith("data:image/png;base64,"), url);
  assert.ok(!url.includes("blob:"), url);
  assert.strictEqual(scope.URL.createObjectURL({ not: "local" }), "native-url", "a non-local object falls back");
  // A data: URL has nothing to release; revoke is a no-op rather than the
  // native one (which would refuse a data: URL on some engines).
  assert.strictEqual(typeof scope.URL.revokeObjectURL, "function");
  scope.URL.revokeObjectURL(url);
  assert.deepStrictEqual(calls, [], "revoke must not hand a data: URL to the native revoker");

  // Idempotent, and it never touches the module's own global in Node.
  assert.strictEqual(SHIM.install(scope), false);
});

test("base64 is the engine's base64", () => {
  const source = new Uint8Array([0, 1, 2, 250, 255, 128, 127]);
  assert.strictEqual(SHIM.base64(source), Buffer.from(source).toString("base64"));
  const big = new Uint8Array(200000);
  for (let i = 0; i < big.length; i++) big[i] = i & 0xff;
  assert.strictEqual(SHIM.base64(big), Buffer.from(big).toString("base64"));
});

test("the shim's code reaches nothing and makes no blob URL", () => {
  const source = fs.readFileSync(SHIM_PATH, "utf8");
  for (const token of ["fetch(", "XMLHttpRequest", "WebSocket", "sendBeacon", "eval(", "new Function"]) {
    assert.ok(!source.includes(token), `the shim contains ${token}`);
  }
  // Comments talk about blob: on purpose; code must not construct one.
  const code = source
    .replace(/\/\*[\s\S]*?\*\//g, "")
    .split("\n").map((line) => line.replace(/\/\/.*$/, "")).join("\n");
  assert.ok(!code.includes('"blob:'), "the shim constructs a blob: URL");
  assert.ok(!code.includes("'blob:"), "the shim constructs a blob: URL");
});
