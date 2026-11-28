/*
 * When the table's next paint happens (task 3498, fix for #3502).
 *
 * # Why this is not just `requestAnimationFrame`
 *
 * The first version of this page drew the column header synchronously and
 * the body from `requestAnimationFrame`. That is invisible until a web view
 * is **occluded**: WebKit stops delivering animation frames to a view it
 * does not consider visible, and then the header is on screen, the body is
 * empty, and there is nothing to scroll -- measured on macOS in the app's
 * own plugin-page WebView (covered window; the frame callback ran once and
 * never again). The same page in a visible view drew four rows at once.
 *
 * So a **forced** paint -- the first one, a sort, a filter, a committed cell
 * edit, a resize, becoming visible -- runs now, in the same turn. Only a
 * **scroll**, which can arrive dozens of times per frame, is coalesced onto
 * an animation frame; if frames are not being delivered there is no scroll
 * to coalesce either.
 *
 * This file is pure and shared with `tools/csv-preview/render-queue.test.cjs`;
 * the page supplies the real `requestAnimationFrame` and its `render`.
 */
(function (root, factory) {
  if (typeof module === "object" && module.exports) module.exports = factory();
  else root.PolterCSVRender = factory();
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  /// `raf(callback)` is the platform's frame scheduler; `render()` draws the
  /// current window. `request(true)` must not depend on `raf` ever calling
  /// back.
  function create(options) {
    var raf = options && options.raf;
    var render = options && options.render;
    if (typeof render !== "function") throw "a render queue needs a render()";
    if (typeof raf !== "function") raf = function (cb) { setTimeout(cb, 0); };

    var scheduled = false;
    return {
      request: function (force) {
        if (force) {
          // **Synchronous, not scheduled.** An occluded view is exactly the
          // case where the frame never comes, and the first paint is the one
          // that must not wait for it.
          render();
          return;
        }
        if (scheduled) return;
        scheduled = true;
        raf(function () {
          scheduled = false;
          render();
        });
      }
    };
  }

  return { create: create };
});
