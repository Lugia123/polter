"use strict";

const PAGE = "http://127.0.0.1:18765/";
const SAVE = PAGE + "save";
const HOST = "com.polter.web_debugger_p0";
const REQUEST_ID = /^p0-[0-9]{1,12}$/;

class UserError extends Error {}

const popups = new Map();
let session;
let stopNotice = "";

function isPage(tab) {
  return tab?.incognito === false && tab.url === PAGE &&
    (!tab.pendingUrl || tab.pendingUrl === PAGE);
}

function current(s) {
  return session === s && !s.revoked;
}

function command(s, method, params) {
  return chrome.debugger.sendCommand(s.target, method, params);
}

function requireCurrent(s) {
  if (!current(s)) throw new UserError("调试授权已结束。");
}

function view(tabId) {
  if (!session || session.target.tabId !== tabId) {
    return { phase: session ? "busy" : "idle", notice: session ? "" : stopNotice };
  }
  const s = session;
  return {
    phase: s.revoked ? "stopping" : s.ready ? "ready" : "starting",
    requestId: s.requestId,
    reportSent: s.reportSent,
    jsError: s.jsError,
    breakpoint: s.breakpoint,
  };
}

function post(port, data) {
  try {
    port.postMessage(data);
  } catch {
    // The popup may have closed while a command was in flight.
  }
}

function publish() {
  for (const [port, binding] of popups) {
    post(port, { state: view(binding.tabId) });
  }
}

function stop(s, notice, detached = false) {
  if (detached) s.detached = true;
  if (!current(s)) return s.cleanup;
  s.revoked = true;
  s.ready = false;
  s.saveRequest = undefined;
  s.contexts.clear();
  s.scripts.clear();
  s.frame = undefined;
  s.requestId = undefined;
  s.reportSent = false;
  s.jsError = false;
  s.breakpoint = false;
  stopNotice = notice;
  s.cleanup = (async () => {
    try {
      await s.attach;
      if (!s.detached) await chrome.debugger.detach(s.target);
    } catch {
      // Attachment can fail or Chrome may already have detached.
    } finally {
      if (session === s) session = undefined;
      publish();
    }
  })();
  publish();
  return s.cleanup;
}

async function checkTab(s, active = false) {
  requireCurrent(s);
  const tab = await chrome.tabs.get(s.target.tabId).catch(() => undefined);
  requireCurrent(s);
  if (!isPage(tab)) {
    stop(s, "页面已离开实验地址，必须重新授权。");
    throw new UserError("页面已离开实验地址。");
  }
  if (active && !tab.active) throw new UserError("请切回已授权标签页。");
}

async function start(tabId) {
  if (session) throw new UserError("已有调试会话正在占用扩展。");
  const tab = await chrome.tabs.get(tabId);
  if (!tab.active || !isPage(tab)) throw new UserError("只允许授权当前实验首页。");
  if (session) throw new UserError("已有调试会话正在占用扩展。");
  stopNotice = "";
  const s = {
    target: { tabId },
    contexts: new Set(),
    scripts: new Map(),
    jsError: false,
    breakpoint: false,
    reportSent: false,
  };
  session = s;
  s.attach = Promise.resolve().then(() => {
    requireCurrent(s);
    return chrome.debugger.attach(s.target, "1.3");
  });
  publish();
  try {
    await s.attach;
    await checkTab(s, true);
    await command(s, "Page.enable");
    requireCurrent(s);
    const { frameTree } = await command(s, "Page.getFrameTree");
    requireCurrent(s);
    const frame = frameTree?.frame;
    if (frame?.url !== PAGE || frame.urlFragment || !frame.id || !frame.loaderId) {
      throw new UserError("调试目标必须是实验首页。");
    }
    s.frame = { id: frame.id, loaderId: frame.loaderId };
    s.startedAt = Date.now();
    for (const domain of ["Runtime", "Network", "DOM", "Debugger"]) {
      await command(s, domain + ".enable");
      requireCurrent(s);
    }
    await checkTab(s, true);
    s.ready = true;
    publish();
  } catch {
    if (current(s)) await stop(s, "无法授权调试，请检查页面及 DevTools。");
    throw new UserError("授权未完成，请检查页面及 DevTools。");
  }
}

function captureNetwork(s, method, params) {
  if (method === "Network.requestWillBeSent") {
    const { requestId, frameId, loaderId, request, redirectResponse, type } = params;
    if (redirectResponse && requestId === s.saveRequest) {
      stop(s, "保存请求发生重定向，必须重新授权。");
      return;
    }
    if (!redirectResponse && frameId === s.frame.id && loaderId === s.frame.loaderId &&
        request?.method === "GET" && request.url === SAVE &&
        (type === "Fetch" || type === "XHR")) {
      if (s.saveRequest !== undefined) {
        stop(s, "已检测到第二次保存，必须重新授权。");
        return;
      }
      s.saveRequest = requestId;
    }
  } else if (method === "Network.responseReceived") {
    const { requestId, response, frameId, loaderId } = params;
    if (requestId !== s.saveRequest || s.requestId || frameId !== s.frame.id ||
        loaderId !== s.frame.loaderId || response?.status !== 422 || response.url !== SAVE ||
        response.fromDiskCache || response.fromServiceWorker || response.fromPrefetchCache) return;
    const matches = Object.entries(response.headers ?? {})
      .filter(([name]) => name.toLowerCase() === "x-request-id");
    const id = matches.length === 1 ? matches[0][1] : undefined;
    if (typeof id === "string" && REQUEST_ID.test(id)) {
      s.requestId = id;
      publish();
    }
  } else if ((method === "Network.loadingFailed" || method === "Network.requestServedFromCache") &&
             params.requestId === s.saveRequest) {
    stop(s, "未观察到可用的保存响应，必须重新授权。");
  }
}

chrome.debugger.onEvent.addListener((source, method, params = {}) => {
  const s = session;
  if (!s || source.tabId !== s.target.tabId || source.sessionId) return;

  if (method === "Debugger.paused") {
    // Issue the resume before inspecting the pause or publishing evidence.
    if (s.detached) return;
    command(s, "Debugger.resume").then(() => {
      const scriptId = params.callFrames?.[0]?.location?.scriptId;
      if (current(s) && s.requestId && params.reason === "other" &&
          s.contexts.has(s.scripts.get(scriptId))) {
        s.breakpoint = true;
        publish();
      }
    }, () => stop(s, "恢复执行失败，调试已断开。"));
    return;
  }
  if (!current(s)) return;
  if ((method === "Page.frameNavigated" && !params.frame?.parentId) ||
      (method === "Page.navigatedWithinDocument" && params.frameId === s.frame?.id) ||
      (method === "Page.frameStartedNavigating" &&
        (!s.frame || params.frameId === s.frame.id))) {
    stop(s, "页面发生导航，必须重新授权。");
    return;
  }
  if (!s.frame) return;

  if (method === "Runtime.executionContextCreated") {
    const { id, auxData } = params.context;
    if (auxData?.isDefault && auxData.frameId === s.frame.id) s.contexts.add(id);
  } else if (method === "Runtime.executionContextDestroyed") {
    s.contexts.delete(params.executionContextId);
  } else if (method === "Debugger.scriptParsed" && s.contexts.has(params.executionContextId)) {
    s.scripts.set(params.scriptId, params.executionContextId);
  } else if (method === "Runtime.executionContextsCleared") {
    stop(s, "页面执行上下文已清除，必须重新授权。");
  } else if (method === "Runtime.consoleAPICalled" || method === "Runtime.exceptionThrown") {
    const exception = method === "Runtime.exceptionThrown" ? params.exceptionDetails : undefined;
    const contextId = exception?.executionContextId ?? params.executionContextId;
    if (s.requestId && (exception || params.type === "error") && params.timestamp >= s.startedAt &&
        s.contexts.has(contextId)) {
      s.jsError = true;
      publish();
    }
  } else if (method.startsWith("Network.")) {
    captureNetwork(s, method, params);
  }
});

chrome.debugger.onDetach.addListener((source, reason) => {
  const s = session;
  if (s && source.tabId === s.target.tabId) {
    const notice = reason === "target_closed" ? "标签页已关闭。" : "调试器已断开，必须重新授权。";
    stop(s, notice, true);
  }
});

chrome.tabs.onRemoved.addListener((tabId) => {
  if (session?.target.tabId === tabId) stop(session, "标签页已关闭。");
});

chrome.tabs.onUpdated.addListener((tabId, change) => {
  if (session?.target.tabId !== tabId) return;
  if (change.url !== undefined || change.status === "loading" || change.discarded === true) {
    stop(session, "页面发生导航或卸载，必须重新授权。");
  }
});

async function inspect(s) {
  const { root } = await command(s, "DOM.getDocument", { depth: 0 });
  requireCurrent(s);
  if (root?.documentURL !== PAGE) {
    stop(s, "调试目标已切换，必须重新授权。");
    throw new UserError("调试目标已切换。");
  }
  const { nodeIds } = await command(s, "DOM.querySelectorAll", {
    nodeId: root.nodeId, selector: "button",
  });
  await checkTab(s, true);
  return { buttons: nodeIds.length };
}

async function act(tabId, action) {
  if (action === "grant") return start(tabId);
  const s = session;
  if (!s || s.target.tabId !== tabId) throw new UserError("此标签页尚未授权。");
  if (action === "revoke") return stop(s, "授权已撤销。");
  if (!s.ready || !current(s)) throw new UserError("调试会话尚未就绪。");
  await checkTab(s, true);
  switch (action) {
    case "dom":
      return { dom: await inspect(s) };
    case "screenshot": {
      const { data } = await command(s, "Page.captureScreenshot", {
        format: "png", fromSurface: true, captureBeyondViewport: false,
      });
      await checkTab(s, true);
      return { screenshot: data };
    }
    case "report": {
      const requestId = s.requestId;
      if (!requestId) throw new UserError("请先在实验页面点击保存，等待 HTTP 422。");
      const dom = await inspect(s);
      requireCurrent(s);
      if (s.reportSent) throw new UserError("本次授权已发送过报告。");
      const errors = [{ code: "HTTP_422" }];
      if (s.jsError) errors.push({ code: "JS_ERROR" });
      s.reportSent = true;
      publish();
      const ack = await chrome.runtime.sendNativeMessage(HOST, {
        v: 1, type: "report", requestId, errors, dom, breakpoint: s.breakpoint,
      }).catch(() => { throw new UserError("本机宿主未能确认报告。"); });
      requireCurrent(s);
      if (ack?.v !== 1 || ack.ok !== true || ack.requestId !== requestId ||
          Object.keys(ack).length !== 3) throw new UserError("本机宿主确认不匹配。");
      return { ack: requestId };
    }
    default:
      throw new UserError("未知操作。");
  }
}

chrome.runtime.onConnect.addListener((port) => {
  if (port.name !== "p0-popup" || port.sender?.id !== chrome.runtime.id ||
      port.sender.url !== chrome.runtime.getURL("popup.html")) return;
  const binding = { tabId: undefined };
  popups.set(port, binding);
  port.onDisconnect.addListener(() => popups.delete(port));
  port.onMessage.addListener(async ({ tabId, action, id }) => {
    if (binding.tabId === undefined) {
      if (action !== "bind" || !Number.isInteger(tabId) || tabId < 0) return;
      binding.tabId = tabId;
      post(port, { state: view(tabId) });
      return;
    }
    const previous = session;
    try {
      const result = await act(binding.tabId, action);
      const data = result ?? {};
      if (("screenshot" in data || "dom" in data || "ack" in data) && !current(previous)) return;
      post(port, { id, ...data });
    } catch (error) {
      // Avoid reflecting arbitrary Chrome, page, and native-host diagnostics.
      if (action !== "grant" && action !== "revoke" && previous && !current(previous)) return;
      post(port, { id, error: error instanceof UserError
        ? error.message : "操作失败，请检查实验页面及调试状态。" });
    }
  });
});
