(() => {
  const encoder = new TextEncoder();
  const byteLength = (frame) => encoder.encode(JSON.stringify(frame)).length;
  const stats = {
    host: "com.polter.web_debugger.debug", prefix: "debug", read: "dom_read",
    result: "dom_result", requestLimit: 512, resultLimit: 512,
  };
  const attach = {
    host: "com.polter.web_debugger.attach", prefix: "attach", read: "attach_run",
    result: "attach_result", requestLimit: 2048, resultLimit: 16384,
  };
  const u32 = (value) => Number.isInteger(value) && value >= 0 && value <= 0xffffffff;

  function fields(frame, ...expected) {
    return Object.keys(frame).length === expected.length &&
      expected.every((key) => Object.hasOwn(frame, key));
  }

  const noArgs = new Set([
    "stack", "stepOver", "stepInto", "stepOut", "resume", "console", "network", "performance",
  ]);
  const validText = (value, limit) => typeof value === "string" && Boolean(value.trim()) && value.length <= limit;
  const validPosition = (value) => Number.isSafeInteger(value) && value >= 0;

  const observations = new Set(["scripts", "stack", "console", "network", "dom", "css", "performance"]);
  const interactions = new Set(["click", "input"]);
  const scopes = new Set(["observe", "control", "interact"]);

  function validCommand({ action, args }, scope) {
    if (scope === "observe" && !observations.has(action) ||
        (scope === "interact") !== interactions.has(action)) return false;
    if (!args || typeof args !== "object" || Array.isArray(args)) return false;
    if (noArgs.has(action)) return fields(args);
    switch (action) {
      case "scripts":
        return fields(args) || (fields(args, "cursor") && u32(args.cursor));
      case "dom":
      case "click":
      case "css":
        return fields(args, "selector") && PolterDiagnostics.validSelector(args.selector);
      case "input":
        return fields(args, "selector", "text") && typeof args.text === "string" &&
          PolterDiagnostics.validSelector(args.selector);
      case "setBreakpoint":
        return (fields(args, "scriptId", "lineNumber") ||
                (fields(args, "scriptId", "lineNumber", "columnNumber") && validPosition(args.columnNumber))) &&
          validText(args.scriptId, 1024) && validPosition(args.lineNumber);
      case "removeBreakpoint":
        return fields(args, "breakpointId") && validText(args.breakpointId, 1024);
      default:
        return false;
    }
  }

  function fitResult(frame, action, args, value) {
    let records;
    let key;
    let metadata = {};
    let sourceTruncated = false;
    switch (action) {
      case "scripts":
        records = value.scripts;
        sourceTruncated = value.truncated;
        key = "scripts";
        break;
      case "console":
      case "network":
        records = value;
        sourceTruncated = value.truncated;
        key = "events";
        break;
      case "stack":
        records = value.frames;
        key = "frames";
        metadata = { paused: value.paused };
        sourceTruncated = value.truncated;
        break;
      case "css":
        return { styles: value };
      case "performance":
        return { metrics: value };
      default:
        return value;
    }
    if (!Array.isArray(records)) throw new Error("Invalid list result");
    const result = { ...metadata, [key]: [], truncated: false };
    const cursor = args.cursor ?? 0;
    // Reserve the largest possible next offset before fitting records.
    // The final page drops this field, including when the source lost records.
    if (action === "scripts" && records.length) result.nextCursor = cursor + records.length;
    // Budget with the full envelope and separators. Keep records in module order.
    let used = byteLength({ ...frame, ok: true, result });
    for (const record of records) {
      const size = byteLength(record) + Number(result[key].length > 0);
      if (used + size > attach.resultLimit) break;
      used += size;
      result[key].push(record);
    }
    const omitted = result[key].length < records.length;
    result.truncated = Boolean(sourceTruncated || omitted);
    if (action === "scripts" && omitted) {
      if (!result.scripts.length) throw new Error("Script record exceeds frame budget");
      result.nextCursor = cursor + result.scripts.length;
    } else {
      delete result.nextCursor;
    }
    return result;
  }

  function openChannel(protocol, { chrome, document, execute, scope, onReady, onStop }) {
    let port;
    let phase = "pending";
    let inFlight;
    let lastId = 0;
    let deadline;
    let timer;
    let operationTimer;
    let nextScriptsCursor;

    function stop(notify = true) {
      if (phase === "closed") return;
      phase = "closed";
      nextScriptsCursor = undefined;
      clearTimeout(timer);
      clearTimeout(operationTimer);
      if (port) {
        if (notify) {
          try {
            port.postMessage({ type: `${protocol.prefix}_stop` });
          } catch {
            // The native connection may have closed first.
          }
        }
        port.disconnect();
      }
      onStop();
    }

    function setDeadline(ms) {
      clearTimeout(timer);
      deadline = performance.now() + ms;
      timer = setTimeout(stop, ms);
    }

    async function read(request) {
      const { id } = request;
      inFlight = id;
      lastId = id;
      const interaction = scope === "interact";
      const operationTimeout = interaction ? 30_000 : 3000;
      let operationDeadline = performance.now() + operationTimeout;
      let approved = false;
      operationTimer = setTimeout(stop, operationTimeout);
      const envelope = { type: protocol.result, id, document };
      let result = { ...envelope, ok: false };
      function requireAuthorization() {
        if (phase !== "active" || inFlight !== id ||
            performance.now() >= Math.min(deadline, operationDeadline)) {
          stop();
          throw new Error("Debug grant expired");
        }
      }
      function approve() {
        requireAuthorization();
        if (!interaction || approved) throw new Error("Invalid interaction approval");
        port.postMessage({ type: "attach_approved", id, document });
        approved = true;
        clearTimeout(operationTimer);
        operationDeadline = performance.now() + 3000;
        operationTimer = setTimeout(stop, 3000);
      }
      try {
        const value = await execute(request, requireAuthorization, approve);
        if (interaction && !approved) throw new Error("Missing interaction approval");
        if (protocol === stats) {
          const { elements, links, forms } = value;
          if ([elements, links, forms].every(u32)) result = { ...envelope, ok: true, elements, links, forms };
        } else {
          result = { ...envelope, ok: true, result: fitResult(envelope, request.action, request.args, value) };
        }
      } catch {
        // Once execution was authorized, a lost or failed CDP response may
        // leave the effect unknown. Close the stream and never replay it.
        if (approved) {
          stop();
          return;
        }
      }
      if (phase !== "active") return;
      if (performance.now() >= Math.min(deadline, operationDeadline)) {
        stop();
        return;
      }
      clearTimeout(operationTimer);
      inFlight = undefined;
      try {
        const reply = byteLength(result) <= protocol.resultLimit ? result : { ...envelope, ok: false };
        port.postMessage(reply);
        if (request.action === "scripts" && reply.ok) nextScriptsCursor = reply.result.nextCursor;
      } catch {
        stop(false);
      }
    }

    try {
      if (typeof document !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(document)) {
        throw new Error("Invalid document identifier");
      }
      port = chrome.runtime.connectNative(protocol.host);
      port.onDisconnect.addListener(() => {
        void chrome.runtime.lastError;
        stop(false);
      });
      port.onMessage.addListener((frame) => {
        if (phase === "closed") return;
        if (!frame || typeof frame !== "object" || Array.isArray(frame) ||
            byteLength(frame) > protocol.requestLimit || performance.now() >= deadline) {
          stop();
          return;
        }
        if (phase === "pending" && frame.type === `${protocol.prefix}_ready` && fields(frame, "type", "ok")) {
          if (frame.ok !== true) {
            stop();
            return;
          }
          phase = "active";
          setDeadline(60_000);
          onReady();
          return;
        }
        if (phase === "active" && frame.type === protocol.read &&
            (protocol === stats ? fields(frame, "type", "id", "document")
              : fields(frame, "type", "id", "document", "action", "args") && validCommand(frame, scope)) &&
            frame.document === document &&
            (frame.action !== "scripts" || !frame.args.cursor || frame.args.cursor === nextScriptsCursor) &&
            inFlight === undefined && u32(frame.id) && frame.id > lastId) {
          void read(frame);
          return;
        }
        // Cancellation, stop, an invalid sequence, or any unknown message closes the grant.
        stop(frame.type !== `${protocol.prefix}_stop` || !fields(frame, "type"));
      });
      setDeadline(30_000);
      const open = { type: `${protocol.prefix}_open`, document };
      if (protocol === attach) {
        if (!scopes.has(scope)) throw new Error("Invalid attach scope");
        open.scope = scope;
      }
      port.postMessage(open);
    } catch {
      stop(false);
    }
    return { stop };
  }

  globalThis.PolterDebugNative = {
    open({ summarize, ...options }) {
      return openChannel(stats, { ...options, execute: summarize });
    },
    openAttach({ run, ...options }) {
      return openChannel(attach, {
        ...options,
        execute: ({ action, args }, authorize, approve) =>
          run(action, action === "scripts" ? { cursor: args.cursor ?? 0 } : args, authorize, approve),
      });
    },
  };
})();
