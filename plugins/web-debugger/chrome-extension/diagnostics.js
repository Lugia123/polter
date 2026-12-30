(() => {
  "use strict";

  const eventLimit = 100;
  const eventLifetime = 60_000;
  const consoleLevels = new Set(["log", "info", "debug", "warning", "warn", "error", "assert", "trace"]);
  const httpMethods = new Set(["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]);
  const nodeTags = new Set([
    "a", "article", "button", "div", "form", "h1", "h2", "h3", "img", "input",
    "label", "li", "main", "option", "p", "section", "select", "span", "table",
    "td", "textarea", "th", "tr", "ul",
  ]);
  const styleEnums = new Map([
    ["display", new Set(["none", "block", "inline", "inline-block", "flex", "inline-flex", "grid", "inline-grid", "contents", "table", "table-cell", "list-item"])],
    ["visibility", new Set(["visible", "hidden", "collapse"])],
    ["position", new Set(["static", "relative", "absolute", "fixed", "sticky"])],
    ["overflow-x", new Set(["visible", "hidden", "scroll", "auto", "clip"])],
    ["overflow-y", new Set(["visible", "hidden", "scroll", "auto", "clip"])],
  ]);
  const styleLengths = new Set(["width", "height", "font-size", "line-height"]);
  const metricNames = new Set([
    "Documents", "Frames", "Nodes", "LayoutCount", "RecalcStyleCount",
    "LayoutDuration", "RecalcStyleDuration", "ScriptDuration", "TaskDuration",
    "JSHeapUsedSize", "JSHeapTotalSize", "DomContentLoaded", "NavigationStart",
  ]);
  const fields = new Map([
    ["console", []], ["network", []], ["dom", ["selector"]], ["domSummary", []], ["css", ["selector"]],
    ["performance", []], ["screenshot", []], ["click", ["selector"]],
    ["input", ["selector", "text"]],
  ]);

  // These functions run in a top-level isolated world. No caller-supplied
  // strings are interpolated into their source.
  function domSummary() {
    if (this !== document) return null;
    return {
      elements: document.querySelectorAll("*").length,
      links: document.querySelectorAll("a[href]").length,
      forms: document.querySelectorAll("form").length,
    };
  }

  function screenshotLayout(phase, crop) {
    if (this !== document) return null;
    const key = Symbol.for("PolterDiagnostics.screenshot");
    if (phase === "check") return globalThis[key]?.bind(crop) ?? null;
    if (phase !== "start") return globalThis[key]?.finish(phase === "finish") ?? null;
    globalThis[key]?.finish(false);
    const regions = document.querySelectorAll("[data-polter-screenshot]");
    const region = regions.length === 1 ? regions[0] : null;

    const selector = [
      "form", "form *", "input", "textarea", "select", "button", "button *", "label", "label *",
      "[contenteditable]", "[contenteditable] *",
      ":is([role='textbox'],[role='combobox'],[role='spinbutton'])",
      ":is([role='textbox'],[role='combobox'],[role='spinbutton']) *",
      "[data-sensitive]", "[data-sensitive] *", "[data-private]", "[data-private] *",
      "iframe", "frame", "fencedframe", "object", "embed", "portal", "canvas", "video",
    ].join(",");

    function measure() {
      const viewport = visualViewport;
      if (!viewport || viewport.scale !== 1 || viewport.offsetLeft || viewport.offsetTop ||
          document.readyState !== "complete" || document.fonts.status !== "loaded" ||
          document.visibilityState !== "visible" || document.fullscreenElement ||
          document.querySelector("dialog[open], :popover-open, select:open") ||
          document.getAnimations().length) return null;

      const width = innerWidth;
      const height = innerHeight;
      const ratio = devicePixelRatio;
      let suggestedCrop;
      if (region?.isConnected && region.getClientRects().length === 1 &&
          getComputedStyle(region).visibility === "visible") {
        const rect = region.getBoundingClientRect();
        const bounds = [Math.ceil(rect.left), Math.ceil(rect.top), Math.floor(rect.right), Math.floor(rect.bottom)];
        if (bounds[0] >= 0 && bounds[1] >= 0 && bounds[2] <= width && bounds[3] <= height &&
            bounds[0] < bounds[2] && bounds[1] < bounds[3]) suggestedCrop = bounds;
      }
      const targets = document.querySelectorAll(selector);
      if (targets.length > 512) return null;
      const masks = [];
      const checked = new Set();
      for (const target of targets) {
        for (const pseudo of ["::before", "::after"]) {
          const generated = getComputedStyle(target, pseudo).content;
          if (generated !== "none" && generated !== "normal") return null;
        }
        for (let element = target; element && !checked.has(element); element = element.parentElement) {
          const style = getComputedStyle(element);
          if (style.filter !== "none" || style.transform !== "none" ||
              style.scale !== "none" || style.rotate !== "none" || style.translate !== "none" ||
              style.getPropertyValue("-webkit-box-reflect") !== "none" ||
              style.textShadow !== "none" ||
              style.display === "contents") return null;
          checked.add(element);
        }
        for (const rect of target.getClientRects()) {
          if (rect.width <= 0 || rect.height <= 0) continue;
          // Allow for ink around controls and pixel rounding at the mask edge.
          const left = Math.max(0, Math.floor(rect.left) - 16);
          const top = Math.max(0, Math.floor(rect.top) - 16);
          const right = Math.min(width, Math.ceil(rect.right) + 16);
          const bottom = Math.min(height, Math.ceil(rect.bottom) + 16);
          if (right > left && bottom > top) masks.push([left, top, right, bottom]);
          if (masks.length > 512) return null;
        }
      }
      return { width, height, ratio, masks, suggestedCrop };
    }

    const initial = measure();
    if (!initial) return null;
    const signature = JSON.stringify(initial);
    function sample(points) {
      return points.map(([x, y]) => {
        const node = document.elementFromPoint(x, y);
        if (!node) return null;
        const { left, top, width, height } = node.getBoundingClientRect();
        return { node, rect: [left, top, width, height] };
      });
    }
    function sameSample(before, after) {
      return before.every((entry, index) => {
        const other = after[index];
        return entry === null ? other === null : other?.node === entry.node &&
          entry.rect.every((value, axis) => other.rect[axis] === value);
      });
    }
    const viewportPoints = [0.1, 0.3, 0.5, 0.7, 0.9].flatMap((x) =>
      [0.1, 0.3, 0.5, 0.7, 0.9].map((y) => [initial.width * x, initial.height * y]));
    const viewportSample = sample(viewportPoints);
    let cropPoints;
    let cropSample;
    let changed = false;
    const invalidate = () => { changed = true; };
    const observer = new MutationObserver(invalidate);
    observer.observe(document, { attributes: true, childList: true, characterData: true, subtree: true });
    const events = ["scroll", "resize", "visibilitychange", "load", "focusin", "focusout"];
    for (const event of events) addEventListener(event, invalidate, true);
    const viewport = visualViewport;
    viewport.addEventListener("resize", invalidate);
    viewport.addEventListener("scroll", invalidate);

    let frame;
    function checkFrame() {
      if (JSON.stringify(measure()) !== signature ||
          !sameSample(viewportSample, sample(viewportPoints)) ||
          (cropSample && !sameSample(cropSample, sample(cropPoints)))) invalidate();
      if (!changed) frame = requestAnimationFrame(checkFrame);
    }
    frame = requestAnimationFrame(checkFrame);
    const timer = setTimeout(() => finish(false), 33_000);

    function check() {
      if (observer.takeRecords().length) invalidate();
      return !changed && JSON.stringify(measure()) === signature &&
        sameSample(viewportSample, sample(viewportPoints)) &&
        (!cropSample || sameSample(cropSample, sample(cropPoints))) ? initial : null;
    }

    function finish(verify) {
      const verified = verify ? check() : null;
      observer.disconnect();
      for (const event of events) removeEventListener(event, invalidate, true);
      viewport.removeEventListener("resize", invalidate);
      viewport.removeEventListener("scroll", invalidate);
      cancelAnimationFrame(frame);
      clearTimeout(timer);
      delete globalThis[key];
      return verified;
    }
    function bind(bounds) {
      if (!check() || cropSample || !Array.isArray(bounds) || bounds.length !== 4 ||
          !bounds.every(Number.isInteger)) return null;
      const [left, top, right, bottom] = bounds;
      if (left < 0 || top < 0 || right > initial.width || bottom > initial.height ||
          right <= left || bottom <= top) return null;
      cropPoints = [0.1, 0.5, 0.9].flatMap((x) => [0.1, 0.5, 0.9].map((y) =>
        [left + (right - left) * x, top + (bottom - top) * y]));
      cropSample = sample(cropPoints);
      return initial;
    }
    globalThis[key] = { bind, finish };
    return initial;
  }

  function interaction(phase, action, selector, token, text) {
    const key = Symbol.for("PolterDiagnostics.interaction");
    const previous = globalThis[key];
    if (phase === "cancel" && previous?.token !== token) return null;
    const changed = previous?.finish();
    delete globalThis[key];
    if (phase === "cancel") return null;
    if (!(this instanceof HTMLElement) || this.ownerDocument !== document || !this.isConnected ||
        document.visibilityState !== "visible" || this.getRootNode() !== document ||
        this.closest("a,area,iframe,object,embed,[inert],[data-sensitive],[data-private]") ||
        this.matches(":disabled") || !this.getClientRects().length ||
        getComputedStyle(this).visibility !== "visible") return null;
    const matches = document.querySelectorAll(selector);
    if (matches.length !== 1 || matches[0] !== this) return null;
    const type = this.type;
    if (action === "click") {
      if (!(this instanceof HTMLButtonElement || this instanceof HTMLInputElement) ||
          !["button", "reset", "submit", "checkbox", "radio"].includes(type)) return null;
    } else if (action === "input") {
      const autocomplete = (this.getAttribute("autocomplete") || this.form?.getAttribute("autocomplete") || "").trim().toLowerCase();
      if (this.readOnly || (autocomplete && autocomplete !== "off" && autocomplete !== "on") ||
          this.getAttribute("inputmode") === "numeric" || this.getAttribute("inputmode") === "decimal" ||
          !(this instanceof HTMLTextAreaElement || (this instanceof HTMLInputElement && type === "text")) ||
          /pass(word)?|secret|credential|token|otp|\bpin\b|card|credit|ssn|account|sign.?in|log.?in|payment|bank|routing|auth|code|身份证|密码|验证码|银行卡/i.test(
            [this.id, this.name, this.getAttribute("aria-label"), this.getAttribute("title"), this.placeholder,
              this.form?.id, this.form?.name, this.form?.getAttribute("aria-label"), this.form?.getAttribute("action"),
              ...Array.from(this.labels || [], (label) => label.textContent.slice(0, 512))].join(" "))) return null;
      if (this.form?.querySelector("input[type=password],input[type=file],[autocomplete*=one-time-code],[autocomplete*=cc-]")) return null;
    } else return null;
    const form = this.form;
    const target = form && (this.getAttribute("formtarget") || form.target || document.querySelector("base[target]")?.target);
    let destination = null;
    if (form) {
      destination = new URL(this.getAttribute("formaction") || form.action, document.baseURI);
      if (!["http:", "https:"].includes(destination.protocol) || destination.origin !== location.origin ||
          (target && target.toLowerCase() !== "_self")) return null;
    }
    const viewport = visualViewport;
    if (!viewport || viewport.scale !== 1 || viewport.offsetLeft || viewport.offsetTop ||
        document.fullscreenElement || document.querySelector("dialog[open], :popover-open")) return null;
    const rect = this.getBoundingClientRect();
    const bounds = [rect.x, rect.y, rect.width, rect.height];
    if (this.getClientRects().length !== 1 || bounds.some((n) => !Number.isFinite(n)) ||
        rect.width < 4 || rect.height < 4 || rect.left < 0 || rect.top < 0 ||
        rect.right > innerWidth || rect.bottom > innerHeight) return null;
    const samples = [
      [rect.left + rect.width / 2, rect.top + rect.height / 2],
      [rect.left + 1, rect.top + 1], [rect.right - 1, rect.top + 1],
      [rect.left + 1, rect.bottom - 1], [rect.right - 1, rect.bottom - 1],
    ];
    const obscured = ([x, y]) => !this.contains(document.elementFromPoint(x, y));
    if (samples.some(obscured)) return null;
    const elements = document.getElementsByTagName("*");
    if (elements.length > 4096) return null;
    for (const element of elements) {
      if (element.contains(this) || this.contains(element)) continue;
      const other = element.getBoundingClientRect();
      const left = Math.max(rect.left, other.left);
      const top = Math.max(rect.top, other.top);
      const right = Math.min(rect.right, other.right);
      const bottom = Math.min(rect.bottom, other.bottom);
      if (left >= right || top >= bottom) continue;
      const style = getComputedStyle(element);
      if (style.visibility !== "visible" || style.opacity === "0") continue;
      if (style.pointerEvents === "none" && style.position !== "static") return null;
      if (obscured([(left + right) / 2, (top + bottom) / 2])) return null;
    }
    const identity = JSON.stringify([
      this.localName, type, this.id, this.name, destination?.href, target,
      bounds, innerWidth, innerHeight, scrollX, scrollY, devicePixelRatio,
    ]);
    if (phase === "prepare") {
      const node = this;
      let moved = false;
      const invalidate = () => { moved = true; };
      const recordChanges = (records) => {
        for (const { target, addedNodes, removedNodes } of records) {
          if (target === node || node.contains(target) ||
              (target instanceof Element && target.contains(node) &&
               (!addedNodes.length && !removedNodes.length ||
                [...addedNodes, ...removedNodes].some((child) => child.contains(node))))) {
            invalidate();
          }
        }
      };
      const observer = new MutationObserver(recordChanges);
      observer.observe(document, { attributes: true, childList: true, subtree: true });
      addEventListener("scroll", invalidate, true);
      addEventListener("resize", invalidate, true);
      const timer = setTimeout(() => {
        finish();
        if (globalThis[key]?.token === token) delete globalThis[key];
      }, 30_000);
      function finish() {
        recordChanges(observer.takeRecords());
        observer.disconnect();
        removeEventListener("scroll", invalidate, true);
        removeEventListener("resize", invalidate, true);
        clearTimeout(timer);
        return moved;
      }
      globalThis[key] = { node: new WeakRef(this), token, identity, form, finish, expires: performance.now() + 30_000 };
      return { tag: this.localName, type, rect: bounds, viewport: [innerWidth, innerHeight] };
    }
    if (!previous || changed || previous.node.deref() !== this || previous.token !== token ||
        previous.form !== form || previous.identity !== identity || performance.now() >= previous.expires) return null;
    if (action === "click") {
      HTMLElement.prototype.click.call(this);
    } else {
      const prototype = this instanceof HTMLTextAreaElement ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
      Object.getOwnPropertyDescriptor(prototype, "value").set.call(this, text);
      this.dispatchEvent(new Event("input", { bubbles: true, composed: true }));
    }
    return true;
  }

  function route(url) {
    try {
      const parsed = new URL(url);
      if (parsed.protocol !== "https:" && parsed.protocol !== "http:") return null;
      const depth = parsed.pathname.split("/").filter(Boolean).length;
      return depth <= 8 ? "/" + Array(depth).fill(":segment").join("/") : "/:segments";
    } catch {
      return null;
    }
  }

  function correlation(headers) {
    if (!headers || typeof headers !== "object") return undefined;
    for (const [name, value] of Object.entries(headers)) {
      if (name.toLowerCase() === "x-request-id" && typeof value === "string" &&
          /^p0-[0-9]{1,9}$/.test(value)) return value;
    }
  }

  async function redactScreenshot(data, layout) {
    const { width, height, ratio, masks, crop } = layout;
    if (![width, height, ratio].every((value) => Number.isFinite(value) && value > 0) ||
        width * height * ratio ** 2 > 16_000_000 || !Array.isArray(masks) || masks.length > 512 ||
        !Array.isArray(crop) || crop.length !== 4 || !crop.every(Number.isInteger) ||
        crop[0] < 0 || crop[1] < 0 || crop[2] > width || crop[3] > height ||
        crop[0] >= crop[2] || crop[1] >= crop[3] ||
        masks.some((rect) => !Array.isArray(rect) || rect.length !== 4 ||
          !rect.every(Number.isFinite) || rect[0] < 0 || rect[1] < 0 ||
          rect[2] > width || rect[3] > height || rect[2] <= rect[0] || rect[3] <= rect[1])) {
      throw new Error("Screenshot redaction could not be confirmed");
    }
    const png = Uint8Array.from(atob(data), (byte) => byte.charCodeAt(0));
    const image = await createImageBitmap(new Blob([png], { type: "image/png" }));
    try {
      if (Math.abs(image.width - width * ratio) > 1 || Math.abs(image.height - height * ratio) > 1) {
        throw new Error("Screenshot viewport changed");
      }
      const scaleX = image.width / width;
      const scaleY = image.height / height;
      const left = Math.ceil(crop[0] * scaleX);
      const top = Math.ceil(crop[1] * scaleY);
      const right = Math.floor(crop[2] * scaleX);
      const bottom = Math.floor(crop[3] * scaleY);
      if (right <= left || bottom <= top) throw new Error("Screenshot region is empty");
      const canvas = new OffscreenCanvas(right - left, bottom - top);
      const context = canvas.getContext("2d", { alpha: false });
      context.drawImage(image, -left, -top);
      context.fillStyle = "#000000";
      for (const [maskLeft, maskTop, maskRight, maskBottom] of masks) {
        const x = Math.floor(maskLeft * scaleX);
        const y = Math.floor(maskTop * scaleY);
        context.fillRect(x - left, y - top, Math.ceil(maskRight * scaleX) - x, Math.ceil(maskBottom * scaleY) - y);
      }
      const output = await canvas.convertToBlob({ type: "image/png" });
      if (!output.size || output.size > 12 * 1024 * 1024) throw new Error("Screenshot too large");
      const bytes = new Uint8Array(await output.arrayBuffer());
      let binary = "";
      for (let offset = 0; offset < bytes.length; offset += 8192) {
        binary += String.fromCharCode(...bytes.subarray(offset, offset + 8192));
      }
      return { format: "png", data: btoa(binary) };
    } finally {
      image.close();
    }
  }

  function validSelector(value) {
    if (typeof value !== "string" || !value.trim()) return false;
    let count = 0;
    for (const scalar of value) {
      if (++count > 512 || /[\ud800-\udfff]/u.test(scalar)) return false;
    }
    return true;
  }

  function create({ send }) {
    const consoleEvents = [];
    const networkEvents = [];
    const pendingRequests = new Map();
    const contexts = new Set();
    const initialization = new Map();
    let frameId;
    let frameOrigin;
    let consoleSequence = 0;
    const truncated = new Set();
    let consoleStarted;
    let networkStarted = false;
    let capturing = false;
    let disposed = false;

    function requireLive() {
      if (disposed) throw new Error("Diagnostics session ended");
    }

    async function command(method, params = {}) {
      requireLive();
      let result;
      try {
        result = await send(method, params);
      } catch {
        requireLive();
        throw new Error("Diagnostics command failed");
      }
      requireLive();
      return result;
    }

    function initialize(key, setup) {
      if (!initialization.has(key)) {
        initialization.set(key, setup().catch((error) => {
          initialization.delete(key);
          throw error;
        }));
      }
      return initialization.get(key);
    }

    function topFrame() {
      return initialize("frame", async () => {
        const { frameTree } = await command("Page.getFrameTree");
        if (!frameTree?.frame?.id || frameTree.frame.parentId) throw new Error("Top frame unavailable");
        frameId = frameTree.frame.id;
        try { frameOrigin = new URL(frameTree.frame.url).origin; } catch { frameOrigin = undefined; }
        return frameId;
      });
    }

    function prune(events, now) {
      while (events.length && now - events[0].at >= eventLifetime) {
        truncated.add(events);
        events.shift();
      }
    }

    function record(events, value) {
      const at = Date.now();
      prune(events, at);
      if (events.length === eventLimit) {
        truncated.add(events);
        events.shift();
      }
      events.push({ at, value });
    }

    function snapshot(events) {
      prune(events, Date.now());
      const values = events.map(({ value }) => ({ ...value }));
      Object.defineProperty(values, "truncated", { value: truncated.has(events) });
      return values;
    }

    function recordConsole(level, location) {
      if (consoleSequence === 0xffffffff) {
        truncated.add(consoleEvents);
        return;
      }
      const entry = { level, sequence: ++consoleSequence };
      for (const key of ["lineNumber", "columnNumber"]) {
        const n = location?.[key];
        if (Number.isInteger(n) && n >= 0 && n <= 0xffffffff) entry[key] = n;
      }
      record(consoleEvents, entry);
    }

    function networkFailure(params) {
      if (params.canceled) return "canceled";
      if (params.blockedReason) return "blocked";
      switch (params.errorText) {
        case "net::ERR_NAME_NOT_RESOLVED":
        case "net::ERR_DNS_TIMED_OUT": return "dns";
        case "net::ERR_TIMED_OUT":
        case "net::ERR_CONNECTION_TIMED_OUT": return "timeout";
        case "net::ERR_CONNECTION_REFUSED":
        case "net::ERR_CONNECTION_RESET":
        case "net::ERR_CONNECTION_CLOSED":
        case "net::ERR_INTERNET_DISCONNECTED": return "connection";
        default: return "other";
      }
    }

    function onEvent(method, params) {
      if (disposed || !frameId || !params) return;
      switch (method) {
        case "Runtime.executionContextCreated": {
          const context = params.context;
          if (consoleStarted !== undefined && context?.auxData?.frameId === frameId &&
              context.auxData.isDefault === true && Number.isSafeInteger(context.id)) {
            // One default world is expected. Forget a stale one on replacement.
            contexts.clear();
            contexts.add(context.id);
          }
          break;
        }
        case "Runtime.executionContextDestroyed":
          contexts.delete(params.executionContextId);
          break;
        case "Runtime.executionContextsCleared":
          contexts.clear();
          break;
        case "Runtime.consoleAPICalled":
          if (contexts.has(params.executionContextId) && params.timestamp >= consoleStarted &&
              consoleLevels.has(params.type)) {
            recordConsole(params.type, params.stackTrace?.callFrames?.[0]);
          }
          break;
        case "Runtime.exceptionThrown":
          if (contexts.has(params.exceptionDetails?.executionContextId) && params.timestamp >= consoleStarted) {
            recordConsole("exception", params.exceptionDetails);
          }
          break;
        case "Network.requestWillBeSent": {
          if (!networkStarted || typeof params.requestId !== "string" ||
              params.requestId.length > 128) break;

          pendingRequests.delete(params.requestId);
          if (params.frameId !== frameId || !httpMethods.has(params.request?.method) ||
              !Number.isFinite(params.timestamp)) break;

          const path = route(params.request.url);
          if (path === null) break;
          const url = new URL(params.request.url);
          const routeLabel = url.origin === frameOrigin && url.pathname === "/save" ? "save" : undefined;
          if (pendingRequests.size === eventLimit) {
            truncated.add(networkEvents);
            pendingRequests.delete(pendingRequests.keys().next().value);
          }
          pendingRequests.set(params.requestId, {
            at: Date.now(), timestamp: params.timestamp, method: params.request.method, route: path, routeLabel,
          });
          break;
        }
        case "Network.responseReceived": {
          const request = pendingRequests.get(params.requestId);
          pendingRequests.delete(params.requestId);
          const status = params.response?.status;
          if (!request || params.frameId !== frameId || Date.now() - request.at >= eventLifetime ||
              !Number.isInteger(status) || status < 100 || status > 599 ||
              !Number.isFinite(params.timestamp) || params.timestamp < request.timestamp) break;

          const entry = {
            method: request.method,
            route: request.route,
            status,
            durationMs: Math.round((params.timestamp - request.timestamp) * 1000),
          };
          if (request.routeLabel) entry.routeLabel = request.routeLabel;
          const requestId = correlation(params.response.headers);
          if (requestId !== undefined) entry.requestId = requestId;
          record(networkEvents, entry);
          break;
        }
        case "Network.loadingFailed": {
          const request = pendingRequests.get(params.requestId);
          pendingRequests.delete(params.requestId);
          if (!request || Date.now() - request.at >= eventLifetime ||
              !Number.isFinite(params.timestamp) || params.timestamp < request.timestamp) break;
          const entry = {
            method: request.method, route: request.route, failed: networkFailure(params),
            durationMs: Math.round((params.timestamp - request.timestamp) * 1000),
          };
          if (request.routeLabel) entry.routeLabel = request.routeLabel;
          record(networkEvents, entry);
          break;
        }
        case "Network.loadingFinished":
          pendingRequests.delete(params.requestId);
          break;
      }
    }

    async function documentNode() {
      const { root } = await command("DOM.getDocument", { depth: 0, pierce: false });
      if (!Number.isSafeInteger(root?.nodeId) || root.nodeId <= 0 || root.nodeType !== 9) {
        throw new Error("Document unavailable");
      }
      return root.nodeId;
    }

    async function findNode(selector) {
      const rootId = await documentNode();
      const { nodeId } = await command("DOM.querySelector", { nodeId: rootId, selector });
      if (!Number.isSafeInteger(nodeId) || nodeId <= 0) throw new Error("Selector did not match");
      return nodeId;
    }

    async function callOnNode(nodeId, operation, args = []) {
      const id = await topFrame();
      const { executionContextId } = await command("Page.createIsolatedWorld", {
        frameId: id, worldName: "PolterDiagnostics",
      });
      if (!Number.isSafeInteger(executionContextId) || executionContextId <= 0) {
        throw new Error("Top frame context unavailable");
      }
      const { object } = await command("DOM.resolveNode", { nodeId, executionContextId });
      if (!object?.objectId) throw new Error("Element unavailable");
      try {
        const { result, exceptionDetails } = await command("Runtime.callFunctionOn", {
          objectId: object.objectId,
          functionDeclaration: operation.toString(),
          arguments: args.map((value) => ({ value })),
          returnByValue: true,
        });
        if (exceptionDetails) throw new Error("Diagnostics action failed");
        return result?.value;
      } finally {
        if (!disposed) {
          await command("Runtime.releaseObject", { objectId: object.objectId }).catch(() => {});
        }
        requireLive();
      }
    }

    async function write(action, { selector, text }, confirm) {
      if (typeof confirm !== "function") throw new Error("Interaction requires approval");
      const nodeId = await findNode(selector);
      const token = crypto.randomUUID();
      const control = await callOnNode(nodeId, interaction, ["prepare", action, selector, token]);
      if (!control) throw new Error("Interaction denied");
      if (await confirm({ control }) !== true) {
        await callOnNode(nodeId, interaction, ["cancel", action, selector, token]).catch(() => {});
        throw new Error("Interaction denied");
      }
      const parameters = ["execute", action, selector, token];
      if (action === "input") parameters.push(text);
      if (await callOnNode(nodeId, interaction, parameters) !== true) {
        throw new Error("Approved control is no longer eligible");
      }
      return {};
    }

    async function checkScreenshotTree() {
      const { root } = await command("DOM.getDocument", { depth: -1, pierce: true });
      if (root?.nodeType !== 9) throw new Error("Screenshot document unavailable");
      const nodes = [root];
      while (nodes.length) {
        const node = nodes.pop();
        if (node.shadowRoots?.some(({ shadowRootType }) => shadowRootType !== "user-agent") ||
            node.childNodeCount > (node.children?.length ?? 0)) {
          throw new Error("Screenshot contains unverified content");
        }
        // Embedded documents are masked as a whole, never inspected.
        for (const child of node.children ?? []) nodes.push(child);
      }
    }

    async function screenshot(confirm) {
      if (typeof confirm !== "function") throw new Error("Screenshot requires approval");
      if (capturing) throw new Error("Screenshot already in progress");
      capturing = true;
      let guarded = false;
      try {
        const start = await callOnNode(await documentNode(), screenshotLayout, ["start"]);
        if (!start) throw new Error("Screenshot layout unavailable");
        guarded = true;
        const crop = await confirm({ viewport: [start.width, start.height], suggestedCrop: start.suggestedCrop });
        if (!Array.isArray(crop) || crop.length !== 4 || !crop.every(Number.isInteger) ||
            crop[0] < 0 || crop[1] < 0 || crop[2] > start.width || crop[3] > start.height ||
            crop[0] >= crop[2] || crop[1] >= crop[3]) throw new Error("Invalid capture region");
        requireLive();
        await checkScreenshotTree();
        const unchanged = await callOnNode(await documentNode(), screenshotLayout, ["check", crop]);
        if (!unchanged || JSON.stringify(start) !== JSON.stringify(unchanged)) throw new Error("Screenshot layout changed");
        const { data } = await command("Page.captureScreenshot", {
          format: "png", fromSurface: true, captureBeyondViewport: false,
        });
        await checkScreenshotTree();
        const end = await callOnNode(await documentNode(), screenshotLayout, ["finish"]);
        guarded = false;
        if (!end || JSON.stringify(start) !== JSON.stringify(end) || typeof data !== "string" ||
            !data || data.length > 16 * 1024 * 1024) throw new Error("Screenshot unavailable");
        const preview = await redactScreenshot(data, { ...end, crop });
        requireLive();
        return preview;
      } catch {
        requireLive();
        throw new Error("Screenshot redaction could not be confirmed");
      } finally {
        if (guarded && !disposed) {
          try {
            await callOnNode(await documentNode(), screenshotLayout, ["cancel"]);
          } catch {
            // The page-side guard also expires on its own.
          }
        }
        capturing = false;
      }
    }

    // Trusted session code verifies the active document on every send and
    // consumes separate approval for each screenshot, click and input.
    async function run(action, args = {}, confirm) {
      requireLive();
      const allowed = fields.get(action);
      if (!allowed || !args || typeof args !== "object" || Array.isArray(args) ||
          Object.keys(args).length !== allowed.length ||
          !allowed.every((key) => Object.hasOwn(args, key))) {
        throw new Error("Unsupported diagnostics action or arguments");
      }
      if (allowed.includes("selector") && !validSelector(args.selector)) throw new Error("Invalid selector");
      if (action === "input" && (typeof args.text !== "string" || args.text.length > 4096)) {
        throw new Error("Invalid input text");
      }

      switch (action) {
        case "console":
          await initialize("console", async () => {
            await topFrame();
            consoleStarted = Date.now();
            await command("Runtime.enable");
          });
          requireLive();
          return snapshot(consoleEvents);
        case "network":
          await initialize("network", async () => {
            await topFrame();
            networkStarted = true;
            try {
              await command("Network.enable", { maxPostDataSize: 0 });
            } catch (error) {
              networkStarted = false;
              pendingRequests.clear();
              networkEvents.length = 0;
              throw error;
            }
          });
          requireLive();
          return snapshot(networkEvents);
        case "dom": {
          const nodeId = await findNode(args.selector);
          const { node } = await command("DOM.describeNode", { nodeId, depth: 0, pierce: false });
          const attributes = node.attributes ?? [];
          let state;
          for (let i = 0; i + 1 < attributes.length; i += 2) {
            if (attributes[i] === "data-polter-state" && ["idle", "loading", "success", "error"].includes(attributes[i + 1])) {
              state = attributes[i + 1];
            }
          }
          return {
            ...(state ? { state } : {}),
            tag: nodeTags.has(node.localName) ? node.localName : "other",
            childCount: Number.isSafeInteger(node.childNodeCount) ? node.childNodeCount : 0,
          };
        }
        case "domSummary": {
          const summary = await callOnNode(await documentNode(), domSummary);
          requireLive();
          const { elements, links, forms } = summary ?? {};
          if (![elements, links, forms].every((count) =>
            Number.isInteger(count) && count >= 0 && count <= 0xffffffff)) {
            throw new Error("Invalid DOM summary");
          }
          return { elements, links, forms };
        }
        case "css": {
          await initialize("css", async () => {
            await command("DOM.enable");
            await command("CSS.enable");
          });
          const nodeId = await findNode(args.selector);
          const { computedStyle } = await command("CSS.getComputedStyleForNode", { nodeId });
          return Object.fromEntries(computedStyle.filter(({ name, value }) =>
            styleEnums.get(name)?.has(value) ||
            (styleLengths.has(name) && (value === "normal" || /^-?\d{1,6}(?:\.\d{1,6})?px$/.test(value)))
          ).map(({ name, value }) => [name, value]));
        }
        case "performance": {
          await initialize("performance", () => command("Performance.enable"));
          const { metrics } = await command("Performance.getMetrics");
          return Object.fromEntries(metrics.filter(({ name, value }) =>
            metricNames.has(name) && Number.isFinite(value)
          ).map(({ name, value }) => [name, value]));
        }
        case "screenshot":
          return screenshot(confirm);
        case "click":
        case "input":
          return write(action, args, confirm);
      }
    }

    function dispose() {
      disposed = true;
      consoleEvents.length = 0;
      networkEvents.length = 0;
      pendingRequests.clear();
      contexts.clear();
      initialization.clear();
    }

    return { run, onEvent, dispose };
  }

  globalThis.PolterDiagnostics = Object.freeze({ create, validSelector });
})();
