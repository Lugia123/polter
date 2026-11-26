/*
 * A local Blob/FileReader for the document page only (#3498 / #3502).
 *
 * # Why a page needs its own Blob reader
 *
 * The host gives every plugin page a content rule list that blocks every
 * URL but `polter-plugin-page://` and `polter-file://`. WebKit applies that
 * list to Blob/FileReader reads too: in the app's own WKWebView,
 * `new Blob([bytes]).arrayBuffer()` and `FileReader.readAsArrayBuffer()`
 * both reject with `NotReadableError: The I/O read operation failed.`
 * (measured 2026-11-27; see `tools/build-preview-fixes-3502/FIXES.md`).
 * docx-preview turns every **embedded picture** into a Blob and reads it with
 * FileReader, so under the rule list a document's text rendered and its
 * pictures stayed empty.
 *
 * # What this is, and what it is not
 *
 * It is a **local, synchronous byte holder**: the bytes are already in this
 * page (they came from the document's own zip), and this file reads them
 * back as an ArrayBuffer or a `data:` URL. It touches no URL, no network,
 * no disk, and no host rule; it creates no `blob:` URL, so the page's CSP
 * (`img-src 'self' data:`, `font-src 'self' data:`) still names the only
 * shapes that may load, and `connect-src 'none'` still forbids every
 * request. It is installed only by `view-doc`'s page; no other plugin loads
 * it and no host file changes.
 *
 * **It replaces `Blob` and `FileReader` in this page's world only.** The
 * document page itself does not construct a Blob (its bytes go to
 * `docx.renderAsync` directly); what is left is docx-preview's own image and
 * font path, which this makes local.
 *
 * Node tests: `tools/doc-preview/local-blob.test.cjs`.
 */
(function (root, factory) {
  if (typeof module === "object" && module.exports) {
    module.exports = factory();
  } else {
    // In a page, install as the script runs: docx-preview's vendor scripts
    // come after this file and must find the local reader already in place.
    root.PolterLocalBlob = factory();
    root.PolterLocalBlob.install(root);
  }
})(typeof self !== "undefined" ? self : this, function () {
  "use strict";

  /// The bytes of one part a Blob is made of. **Only shapes this page can
  /// already hold**; a native Blob is not one of them (reading it is the
  /// very thing that fails), and saying so is better than a silent empty.
  function bytesOf(part) {
    if (part && part.__localBlob === true) return part._bytes;
    if (part instanceof Uint8Array) return part;
    if (part instanceof ArrayBuffer) return new Uint8Array(part);
    if (ArrayBuffer.isView(part)) return new Uint8Array(part.buffer, part.byteOffset, part.byteLength);
    if (typeof part === "string") return new TextEncoder().encode(part);
    throw new TypeError("local Blob cannot take this part");
  }

  function concatenate(parts) {
    var chunks = [];
    var total = 0;
    for (var i = 0; i < parts.length; i++) {
      var bytes = bytesOf(parts[i]);
      chunks.push(bytes);
      total += bytes.length;
    }
    var out = new Uint8Array(total);
    var at = 0;
    for (var j = 0; j < chunks.length; j++) { out.set(chunks[j], at); at += chunks[j].length; }
    return out;
  }

  function base64(bytes) {
    var binary = "";
    var step = 0x8000;
    for (var i = 0; i < bytes.length; i += step) {
      binary += String.fromCharCode.apply(null, bytes.subarray(i, i + step));
    }
    return btoa(binary);
  }

  function dataURL(type, bytes) {
    return "data:" + (type || "application/octet-stream") + ";base64," + base64(bytes);
  }

  function LocalBlob(parts, options) {
    if (!(this instanceof LocalBlob)) return new LocalBlob(parts, options);
    this._bytes = concatenate(parts || []);
    this.size = this._bytes.length;
    this.type = (options && options.type) || "";
  }
  LocalBlob.prototype.__localBlob = true;
  LocalBlob.prototype.slice = function (start, end, type) {
    var from = start === undefined ? 0 : (start < 0 ? Math.max(this.size + start, 0) : Math.min(start, this.size));
    var to = end === undefined ? this.size : (end < 0 ? Math.max(this.size + end, 0) : Math.min(end, this.size));
    if (to < from) to = from;
    return new LocalBlob([this._bytes.slice(from, to)], { type: type || this.type });
  };
  LocalBlob.prototype.arrayBuffer = function () {
    // A copy, so a caller that transfers it cannot detach this Blob's bytes.
    return Promise.resolve(this._bytes.slice().buffer);
  };
  LocalBlob.prototype.text = function () {
    return Promise.resolve(new TextDecoder().decode(this._bytes));
  };
  Object.defineProperty(LocalBlob.prototype, Symbol.toStringTag, { value: "Blob" });

  function LocalFileReader() {
    this.result = null;
    this.error = null;
    this.readyState = 0;
    this.onload = null;
    this.onloadend = null;
    this.onerror = null;
    this.onabort = null;
    this._listeners = {};
  }
  LocalFileReader.prototype.addEventListener = function (type, fn) {
    (this._listeners[type] || (this._listeners[type] = [])).push(fn);
  };
  LocalFileReader.prototype.removeEventListener = function (type, fn) {
    var list = this._listeners[type] || [];
    var at = list.indexOf(fn);
    if (at >= 0) list.splice(at, 1);
  };
  LocalFileReader.prototype._emit = function (type, event) {
    var handler = this["on" + type];
    if (typeof handler === "function") handler.call(this, event);
    var list = this._listeners[type] || [];
    for (var i = 0; i < list.length; i++) list[i].call(this, event);
  };
  LocalFileReader.prototype._finish = function (fn) {
    var self = this;
    setTimeout(function () {
      try {
        fn();
        self.readyState = 2;
        self._emit("load", { target: self });
      } catch (err) {
        self.error = err;
        self.readyState = 2;
        self._emit("error", { target: self });
      }
      self._emit("loadend", { target: self });
    }, 0);
  };
  LocalFileReader.prototype._read = function (blob, how) {
    this.result = null;
    this.error = null;
    this.readyState = 1;
    if (!blob || blob.__localBlob !== true) {
      this._finish(function () { throw new TypeError("local FileReader only reads a local Blob"); });
      return;
    }
    this._finish(function () {
      if (how === "buffer") this.result = blob._bytes.slice().buffer;
      else if (how === "data") this.result = dataURL(blob.type, blob._bytes);
      else this.result = new TextDecoder().decode(blob._bytes);
    }.bind(this));
  };
  LocalFileReader.prototype.readAsArrayBuffer = function (blob) { this._read(blob, "buffer"); };
  LocalFileReader.prototype.readAsDataURL = function (blob) { this._read(blob, "data"); };
  LocalFileReader.prototype.readAsText = function (blob) { this._read(blob, "text"); };
  LocalFileReader.prototype.abort = function () { this.readyState = 2; this._emit("abort", { target: this }); };

  /// Put the local reader in `scope` (the page's `window`). `URL.createObjectURL`
  /// is kept inside the page too: for a local Blob it answers a `data:` URL,
  /// which is the shape the CSP already names, never a `blob:` URL.
  function install(scope) {
    if (!scope || scope.__polterLocalBlobInstalled) return false;
    var nativeCreate = scope.URL && scope.URL.createObjectURL;
    scope.Blob = LocalBlob;
    scope.FileReader = LocalFileReader;
    if (scope.URL) {
      scope.URL.createObjectURL = function (blob) {
        if (blob && blob.__localBlob === true) return dataURL(blob.type, blob._bytes);
        if (nativeCreate) return nativeCreate.call(scope.URL, blob);
        throw new TypeError("createObjectURL: unsupported object");
      };
      scope.URL.revokeObjectURL = function () {};
    }
    scope.__polterLocalBlobInstalled = true;
    return true;
  }

  return {
    LocalBlob: LocalBlob,
    LocalFileReader: LocalFileReader,
    install: install,
    dataURL: dataURL,
    base64: base64
  };
});
