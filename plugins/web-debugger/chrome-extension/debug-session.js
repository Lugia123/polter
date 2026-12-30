(() => {
  const breakpointActions = new Set([
    "scripts", "setBreakpoint", "stack", "stepOver", "stepInto", "stepOut", "resume", "removeBreakpoint",
  ]);
  const diagnosticsActions = new Set([
    "console", "network", "dom", "css", "performance", "screenshot", "click", "input", "domSummary",
  ]);
  const breakpointMethods = new Set([
    "Debugger.enable", "Debugger.setBreakpoint", "Debugger.removeBreakpoint",
    "Debugger.stepOver", "Debugger.stepInto", "Debugger.stepOut", "Debugger.resume",
  ]);
  const diagnosticsMethods = new Set([
    "Page.getFrameTree", "Runtime.enable", "Network.enable", "DOM.getDocument",
    "DOM.querySelector", "DOM.describeNode", "DOM.enable", "CSS.enable",
    "CSS.getComputedStyleForNode", "Performance.enable", "Performance.getMetrics",
  ]);
  const isolatedMethods = new Set([
    "Page.createIsolatedWorld", "DOM.resolveNode", "Runtime.callFunctionOn", "Runtime.releaseObject",
  ]);

  function create({ chrome, onChange }) {
    let session;
    let transition;

    function expectLive(current) {
      if (session !== current || current.closed) throw new Error("调试授权已结束。");
    }

    function close(current, phase, detached = false) {
      if (session !== current || current.closed) return;
      current.closed = true;
      current.detached = detached;
      current.diagnostics?.dispose();
      current.breakpoints?.dispose();
      onChange(current.tabId, phase);
      // Keep the tab reserved until an in-flight attach or detach has settled.
      transition = (async () => {
        await current.attaching?.catch(() => {});
        if (current.attached && !current.detached) {
          try {
            await chrome.debugger.detach(current.target);
          } catch {
            // Chrome also detaches when its target or extension permission disappears.
          }
        }
        if (session === current) session = undefined;
      })();
    }

    async function checkDocument(current) {
      const [document] = await chrome.scripting.executeScript({
        target: { tabId: current.tabId, documentIds: [current.documentId] },
        func: (expectedUrl) => location.href === expectedUrl,
        args: [current.url],
        injectImmediately: true,
      });
      expectLive(current);
      if (document?.frameId !== 0 || document.documentId !== current.documentId || document.result !== true) {
        throw new Error("页面已更换。");
      }
    }

    async function checkFrame(current) {
      expectLive(current);
      // This browser-side check works while JavaScript is paused at a breakpoint.
      let tree;
      try {
        const tab = await chrome.tabs.get(current.tabId);
        expectLive(current);
        if (!tab?.active || tab.url !== current.url || tab.pendingUrl) throw new Error("页面已更换。");
        tree = await chrome.debugger.sendCommand(current.target, "Page.getFrameTree");
        expectLive(current);
        const frame = tree?.frameTree?.frame;
        if (frame?.id !== current.frameId || frame.loaderId !== current.loaderId) {
          throw new Error("页面已更换。");
        }
      } catch (error) {
        close(current, "ended");
        throw error;
      }
      return tree;
    }

    async function send(current, methods, method, params) {
      if (!methods.has(method)) throw new Error("不支持此调试命令。");
      current.authorize?.();
      const tree = await checkFrame(current);
      current.authorize?.();
      if (method === "Page.getFrameTree") return { frameTree: { frame: tree.frameTree.frame } };
      expectLive(current);
      const result = await chrome.debugger.sendCommand(current.target, method, params);
      expectLive(current);
      return result;
    }

    async function start({ tabId, documentId, url }) {
      if (session && !session.closed) return;
      if (transition) await transition;
      if (session || !chrome.debugger || !Number.isInteger(tabId) ||
          typeof documentId !== "string" || !/^[A-Za-z0-9_-]{1,128}$/.test(documentId)) return;

      const current = { tabId, documentId, url, target: { tabId }, queue: Promise.resolve() };
      session = current;
      onChange(tabId, "starting");
      try {
        const tab = await chrome.tabs.get(tabId);
        if (!tab?.active || tab.url !== url || tab.pendingUrl ||
            !["http:", "https:"].includes(new URL(url).protocol)) throw new Error("页面不可调试。");
        await checkDocument(current);
        current.attaching = chrome.debugger.attach(current.target, "1.3").then(() => {
          current.attached = true;
        });
        await current.attaching;
        expectLive(current);
        const { frameTree: { frame } } = await chrome.debugger.sendCommand(current.target, "Page.getFrameTree");
        await checkDocument(current);
        if (!frame.id || !frame.loaderId || frame.parentId) throw new Error("顶层文档不可用。");
        current.frameId = frame.id;
        current.loaderId = frame.loaderId;
        await send(current, new Set(["Page.enable"]), "Page.enable");
        current.breakpoints = globalThis.PolterBreakpoints.create({
          send: (method, params) => send(current, breakpointMethods, method, params),
        });
        current.diagnostics = globalThis.PolterDiagnostics.create({
          send(method, params) {
            const methods = new Set(diagnosticsMethods);
            if (["click", "input", "domSummary", "screenshot"].includes(current.action)) {
              for (const allowed of isolatedMethods) methods.add(allowed);
            }
            if (current.action === "screenshot") methods.add("Page.captureScreenshot");
            return send(current, methods, method, params);
          },
        });
        current.ready = true;
        onChange(tabId, "active");
      } catch {
        close(current, "unavailable");
      }
    }

    function get(tabId, documentId) {
      const current = session;
      return current?.ready && !current.closed &&
        current.tabId === tabId && current.documentId === documentId ? current : null;
    }

    function run(current, action, args, authorize, confirm) {
      const module = breakpointActions.has(action) ? current.breakpoints
        : diagnosticsActions.has(action) ? current.diagnostics : undefined;
      if (!module) return Promise.reject(new Error("不支持此调试操作。"));
      const operation = current.queue.then(async () => {
        authorize?.();
        await checkFrame(current);
        authorize?.();
        current.action = action;
        current.authorize = authorize;
        try {
          const result = await module.run(action, args, confirm);
          await checkFrame(current);
          authorize?.();
          return result;
        } finally {
          current.action = undefined;
          current.authorize = undefined;
        }
      });
      current.queue = operation.catch(() => {});
      return operation;
    }

    function isRoot(source) {
      return session && source.tabId === session.tabId &&
        source.sessionId === undefined && source.targetId === undefined && source.extensionId === undefined;
    }

    chrome.debugger?.onEvent.addListener((source, method, params) => {
      if (!isRoot(source) || session.closed) return;
      const current = session;
      if ((method === "Page.frameNavigated" && !params.frame.parentId &&
           (params.frame.id !== current.frameId || params.frame.loaderId !== current.loaderId)) ||
          (method === "Page.navigatedWithinDocument" && params.frameId === current.frameId)) {
        close(current, "ended");
        return;
      }
      if (method === "Debugger.scriptParsed" &&
          (params.executionContextAuxData?.frameId !== current.frameId ||
           params.executionContextAuxData.isDefault !== true)) return;
      current.breakpoints?.onEvent(method, params);
      current.diagnostics?.onEvent(method, params);
    });
    chrome.debugger?.onDetach.addListener((source) => {
      if (isRoot(source)) close(session, "detached", true);
    });

    return {
      start,
      get,
      run,
      stop(tabId, phase = "ended") {
        if (session && (tabId === undefined || session.tabId === tabId)) close(session, phase);
      },
      tabActivated(tabId) {
        if (session && session.tabId !== tabId) close(session, "ended");
      },
    };
  }

  globalThis.PolterDebugSession = { create };
})();
