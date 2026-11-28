#!/usr/bin/env node
/*
 * `view-csv`'s paint scheduler, tested under Node (task 3498 fix, #3502).
 *
 * Run: node --test tools/csv-preview/render-queue.test.cjs
 *
 * The bug this file exists for: the table's body was drawn only from
 * `requestAnimationFrame`. In a WebView WebKit considers occluded, frames
 * stop arriving, so the header (synchronous) was on screen and the body was
 * empty, with nothing to scroll. The measurement was made in the app's own
 * WKWebView on 2026-11-27: covered window, frame callbacks ran once and then
 * stopped; visible window, the same page drew four rows.
 *
 * The rule, therefore: **a forced paint must not depend on the frame
 * scheduler at all**, and only a scroll may be coalesced onto one. These
 * tests use a fake `raf` that never calls back, which is exactly the
 * occluded case, and assert the forced paint still happened.
 *
 * Floors (measured 2026-11-27):
 *   - make `request(force)` always go through `raf` -> the first test reds,
 *     and it is the test whose name is the bug;
 *   - drop the `scheduled` guard -> the coalescing test reds;
 *   - call `render` twice for one non-forced request -> same.
 */
"use strict";

const test = require("node:test");
const assert = require("node:assert");
const path = require("node:path");

const QUEUE = require(path.join(__dirname, "..", "..", "plugins", "view-csv", "page", "render-queue.js"));

// A frame scheduler that never delivers -- the occluded web view.
function deadFrames() {
  return { calls: 0, raf: function () { this.calls++; } };
}

test("a forced paint happens now, with no frame ever delivered", () => {
  let paints = 0;
  const frames = deadFrames();
  const queue = QUEUE.create({ raf: frames.raf.bind(frames), render: () => { paints++; } });
  queue.request(true);
  assert.strictEqual(paints, 1);
  assert.strictEqual(frames.calls, 0);
});

test("a scroll paint waits for a frame, and one frame paints once", () => {
  let paints = 0;
  let pending = null;
  const queue = QUEUE.create({
    raf: (cb) => { pending = cb; },
    render: () => { paints++; },
  });
  queue.request(false);
  assert.strictEqual(paints, 0);
  assert.ok(pending);
  pending();
  assert.strictEqual(paints, 1);
});

test("many scroll requests in one frame are one paint", () => {
  let paints = 0;
  let frames = 0;
  let pending = null;
  const queue = QUEUE.create({
    raf: (cb) => { frames++; pending = cb; },
    render: () => { paints++; },
  });
  queue.request(false);
  queue.request(false);
  queue.request(false);
  assert.strictEqual(frames, 1, "a second frame was scheduled while one was pending");
  pending();
  assert.strictEqual(paints, 1);
  queue.request(false);
  assert.strictEqual(frames, 2, "the queue did not schedule again after painting");
});

test("a forced paint while a scroll frame is pending does not wait for it", () => {
  let paints = 0;
  let pending = null;
  const queue = QUEUE.create({
    raf: (cb) => { pending = cb; },
    render: () => { paints++; },
  });
  queue.request(false);
  queue.request(true);
  assert.strictEqual(paints, 1, "the forced paint waited for the pending frame");
  pending();
  assert.strictEqual(paints, 2, "the pending frame still ran its own paint");
});
