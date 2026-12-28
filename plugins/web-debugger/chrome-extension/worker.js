const sessions = new Map();
const popups = new Map();
const startTimeoutMs = 5_000;

chrome.runtime.onConnect.addListener((port) => {
  if (port.name === "popup" && port.sender?.url === chrome.runtime.getURL("popup.html")) {
    attachPopup(port);
    return;
  }

  const tabId = port.sender?.tab?.id;
  const session = sessions.get(tabId);
  if (!session || session.port || port.sender.frameId !== 0 ||
      !port.sender.documentId || port.name !== session.token) {
    port.disconnect();
    return;
  }

  session.port = port;
  port.onMessage.addListener((count) => {
    if (sessions.get(tabId) !== session || !Number.isSafeInteger(count) || count <= session.count) {
      return;
    }
    session.count = count;
    if (session.phase === "running") publish(tabId, "running", count);
  });
  port.onDisconnect.addListener(() => {
    if (sessions.get(tabId) === session) finish(tabId, "ended");
  });
  session.resolveRelay(port.sender.documentId);
});

function attachPopup(port) {
  port.onDisconnect.addListener(() => popups.delete(port));
  port.onMessage.addListener((message) => {
    if (message?.action === "view" && Number.isInteger(message.tabId)) {
      popups.set(port, message.tabId);
      const session = sessions.get(message.tabId);
      port.postMessage({ phase: session?.phase ?? "idle", count: session?.count ?? 0 });
      return;
    }

    const tabId = popups.get(port);
    if (tabId === undefined) return;
    if (message?.action === "start") void start(tabId, message.expectedUrl);
    if (message?.action === "stop") finish(tabId, "stopped");
  });
}

function publish(tabId, phase, count = 0) {
  for (const [port, viewedTab] of popups) {
    if (viewedTab !== tabId) continue;
    try {
      port.postMessage({ phase, count });
    } catch {
      popups.delete(port);
    }
  }
}

function finish(tabId, phase) {
  const session = sessions.get(tabId);
  if (!session) return;
  sessions.delete(tabId);
  clearTimeout(session.startTimer);
  session.resolveRelay(null);
  session.port?.disconnect();
  publish(tabId, phase);
}

async function start(tabId, expectedUrl) {
  if (sessions.has(tabId)) return;

  let resolveRelay;
  const relayConnected = new Promise((resolve) => { resolveRelay = resolve; });
  const session = {
    phase: "starting",
    token: crypto.randomUUID(),
    count: 0,
    port: null,
    resolveRelay,
    startTimer: setTimeout(() => finish(tabId, "failed"), startTimeoutMs),
  };
  sessions.set(tabId, session);
  publish(tabId, "starting");

  try {
    const tab = await chrome.tabs.get(tabId);
    if (sessions.get(tabId) !== session) return;
    if (!tab.active || !tab.url || !["http:", "https:"].includes(new URL(tab.url).protocol)) {
      finish(tabId, "unavailable");
      return;
    }
    if (tab.url !== expectedUrl) {
      finish(tabId, "ended");
      return;
    }

    // Bind the collector to the document that both received and connected the relay.
    const [relay] = await chrome.scripting.executeScript({
      target: { tabId },
      func: connectPage,
      args: [session.token, tab.url],
      injectImmediately: true,
    });
    if (sessions.get(tabId) !== session) return;
    if (!relay?.result || !relay.documentId) {
      finish(tabId, "ended");
      return;
    }
    const connectedDocument = await relayConnected;
    if (sessions.get(tabId) !== session) return;
    if (connectedDocument !== relay.documentId) {
      finish(tabId, "ended");
      return;
    }

    const [collector] = await chrome.scripting.executeScript({
      target: { tabId, documentIds: [connectedDocument] },
      world: "MAIN",
      func: collectErrors,
      args: [session.token],
      injectImmediately: true,
    });
    if (sessions.get(tabId) !== session) return;
    if (collector?.result !== true || collector.documentId !== connectedDocument) {
      finish(tabId, "ended");
      return;
    }

    clearTimeout(session.startTimer);
    session.phase = "running";
    publish(tabId, "running", session.count);
  } catch {
    if (sessions.get(tabId) === session) finish(tabId, "failed");
  }
}

chrome.tabs.onUpdated.addListener((tabId, change) => {
  if (change.status === "loading" || change.url !== undefined) finish(tabId, "ended");
});
chrome.tabs.onRemoved.addListener((tabId) => finish(tabId, "ended"));
chrome.tabs.onReplaced.addListener((_added, removed) => finish(removed, "ended"));

// This function runs in the extension's isolated world. The page can only
// supply a number through the event, and it cannot use the extension port.
function connectPage(token, expectedUrl) {
  if (location.href !== expectedUrl) return false;

  const port = chrome.runtime.connect({ name: token });
  const startEvent = `${token}:start`;
  const countEvent = `${token}:count`;
  const stopEvent = `${token}:stop`;
  let closed = false;
  let latestCount = 0;
  let sendTimer;

  function allowStart(event) {
    if (!closed) event.preventDefault();
  }

  function relayCount({ detail }) {
    if (closed || !Number.isSafeInteger(detail) || detail <= latestCount) return;
    latestCount = detail;
    if (sendTimer !== undefined) return;
    sendTimer = setTimeout(() => {
      sendTimer = undefined;
      if (closed) return;
      try {
        port.postMessage(latestCount);
      } catch {
        close();
      }
    }, 250);
  }

  function close() {
    if (closed) return;
    closed = true;
    clearTimeout(sendTimer);
    window.removeEventListener(startEvent, allowStart);
    window.removeEventListener(countEvent, relayCount);
    window.removeEventListener("pagehide", close);
    window.dispatchEvent(new Event(stopEvent));
    port.disconnect();
  }

  window.addEventListener(startEvent, allowStart, { once: true });
  window.addEventListener(countEvent, relayCount);
  window.addEventListener("pagehide", close, { once: true });
  port.onDisconnect.addListener(close);
  return true;
}

// The page can interfere with its own callbacks. Its count is informational only.
function collectErrors(token) {
  const startEvent = `${token}:start`;
  const countEvent = `${token}:count`;
  const stopEvent = `${token}:stop`;
  if (window.dispatchEvent(new Event(startEvent, { cancelable: true }))) return false;

  let count = 0;
  function recordError(event) {
    if (event.isTrusted && (event.type === "unhandledrejection" || event instanceof ErrorEvent)) {
      count += 1;
      window.dispatchEvent(new CustomEvent(countEvent, { detail: count }));
    }
  }

  function stop() {
    window.removeEventListener("error", recordError);
    window.removeEventListener("unhandledrejection", recordError);
    window.removeEventListener("pagehide", stop);
    window.removeEventListener(stopEvent, stop);
  }

  window.addEventListener("error", recordError);
  window.addEventListener("unhandledrejection", recordError);
  window.addEventListener("pagehide", stop, { once: true });
  window.addEventListener(stopEvent, stop, { once: true });
  return true;
}
