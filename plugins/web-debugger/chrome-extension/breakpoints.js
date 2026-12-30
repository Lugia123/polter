(() => {
  const movement = new Map([
    ["stepOver", "Debugger.stepOver"],
    ["stepInto", "Debugger.stepInto"],
    ["stepOut", "Debugger.stepOut"],
    ["resume", "Debugger.resume"],
  ]);

  function scriptUrl(value) {
    try {
      const url = new URL(value);
      if (url.protocol === "http:" || url.protocol === "https:") {
        return (url.origin + url.pathname).slice(0, 1024);
      }
    } catch {
      // Anonymous scripts may have no URL.
    }
    return "";
  }

  const controlsOrSurrogates = /[\u0000-\u001f\u007f-\u009f\ud800-\udfff]/u;

  function safeFunctionName(value) {
    if (typeof value !== "string") return "";
    let clean = "";
    for (const scalar of value) {
      if (controlsOrSurrogates.test(scalar)) continue;
      if (clean.length + scalar.length > 256) break;
      clean += scalar;
    }
    return clean;
  }

  function create({ send }) {
    const scripts = new Map();
    const breakpoints = new Set();
    let paused;
    let scriptsTruncated = false;
    let enabled = false;
    let disposed = false;

    async function run(action, args = {}) {
      if (disposed) throw new Error("调试已结束。");
      const keys = Object.keys(args);
      if (action === "setBreakpoint") {
        if (keys.some((key) => !["scriptId", "lineNumber", "columnNumber"].includes(key)) ||
            typeof args.scriptId !== "string" ||
            !Number.isSafeInteger(args.lineNumber) || args.lineNumber < 0 ||
            (args.columnNumber !== undefined &&
             (!Number.isSafeInteger(args.columnNumber) || args.columnNumber < 0))) {
          throw new Error("断点位置无效。");
        }
      } else if (action === "removeBreakpoint") {
        if (keys.length !== 1 || typeof args.breakpointId !== "string") {
          throw new Error("断点无效。");
        }
      } else if (action === "scripts") {
        if (keys.length && (keys.length !== 1 || keys[0] !== "cursor" ||
            !Number.isInteger(args.cursor) || args.cursor < 0 || args.cursor > 0xffffffff)) {
          throw new Error("脚本游标无效。");
        }
      } else if (keys.length || (action !== "stack" && !movement.has(action))) {
        throw new Error("不支持此断点操作。");
      }

      if (!enabled) {
        await send("Debugger.enable");
        enabled = true;
      }

      switch (action) {
        case "scripts": {
          const records = [...scripts.values()];
          // The local view still uses the unpaged list. Native requests
          // always supply an explicit offset, including the initial zero.
          if (args.cursor === undefined) return records;
          if (args.cursor > records.length) throw new Error("脚本游标无效。");
          return { scripts: records.slice(args.cursor), truncated: scriptsTruncated };
        }
        case "stack":
          return { paused: Boolean(paused), frames: paused?.frames ?? [], truncated: paused?.truncated ?? false };
        case "setBreakpoint": {
          const { scriptId, lineNumber, columnNumber = 0 } = args;
          if (!scripts.has(scriptId)) throw new Error("此脚本不在已授权的顶层文档中。");
          const { breakpointId, actualLocation } = await send("Debugger.setBreakpoint", {
            location: { scriptId, lineNumber, columnNumber },
          });
          breakpoints.add(breakpointId);
          return {
            breakpointId,
            actualLocation: {
              scriptId: actualLocation.scriptId,
              lineNumber: actualLocation.lineNumber,
              columnNumber: actualLocation.columnNumber,
            },
          };
        }
        case "removeBreakpoint": {
          const { breakpointId } = args;
          if (!breakpoints.has(breakpointId)) throw new Error("断点不属于此会话。");
          await send("Debugger.removeBreakpoint", { breakpointId });
          breakpoints.delete(breakpointId);
          return {};
        }
        default: {
          if (!paused) throw new Error("脚本尚未暂停。");
          // The next paused/resumed event can arrive before the command response.
          const previous = paused;
          paused = undefined;
          try {
            await send(movement.get(action));
          } catch (error) {
            if (!disposed && !paused) paused = previous;
            throw error;
          }
          return {};
        }
      }
    }

    function onEvent(method, params) {
      if (disposed) return;
      switch (method) {
        case "Debugger.scriptParsed": {
          const { scriptId } = params;
          if (typeof scriptId !== "string" || !scriptId.trim() || scriptId.length > 1024 ||
              controlsOrSurrogates.test(scriptId) || (!scripts.has(scriptId) && scripts.size >= 4096)) {
            scriptsTruncated = true;
          } else {
            scripts.set(scriptId, { scriptId, url: scriptUrl(params.url) });
          }
          break;
        }
        case "Debugger.paused": {
          const frames = params.callFrames ?? [];
          if (!scripts.has(frames[0]?.location?.scriptId)) {
            paused = undefined;
            // A step can enter a same-process subframe. Release it without exposing its stack.
            void send("Debugger.resume").catch(() => {});
            return;
          }
          const visibleFrames = frames.slice(0, 64)
            .filter(({ location }) => scripts.has(location?.scriptId))
            .map(({ functionName, location }) => ({
              functionName: safeFunctionName(functionName),
              scriptId: location.scriptId,
              url: scripts.get(location.scriptId).url,
              lineNumber: location.lineNumber,
              ...(location.columnNumber === undefined ? {} : { columnNumber: location.columnNumber }),
            }));
          paused = { frames: visibleFrames, truncated: visibleFrames.length < frames.length };
          break;
        }
        case "Debugger.resumed":
          paused = undefined;
          break;
      }
    }

    function dispose() {
      disposed = true;
      scripts.clear();
      breakpoints.clear();
      paused = undefined;
    }

    return { run, onEvent, dispose };
  }

  globalThis.PolterBreakpoints = { create };
})();
