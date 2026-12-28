const sessions = new Map();
const popups = new Map();
const startTimeoutMs = 5_000;
const approvalTimeoutMs = 30_000;
const publishTimeoutMs = 5_000;
const shareLifetimeMs = 60_000;
const nativeHost = "com.polter.web_debugger";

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
    if (sessions.get(tabId) !== session) return;
    const share = session.share;
    if (share && session.sharing === "validating" && count?.shareId === share.id &&
        port.sender.documentId === session.documentId &&
        Number.isSafeInteger(count.baseline) && count.baseline >= session.count) {
      session.count = count.baseline;
      share.baseline = count.baseline;
      if (shareExpired(share)) {
        endShare(tabId, session, "unavailable");
      } else {
        clearTimeout(share.relayTimer);
        share.relayDeadline = undefined;
        session.sharing = "active";
      }
    } else if (Number.isSafeInteger(count) && count > session.count) {
      session.count = count;
    } else {
      return;
    }
    if (session.phase === "running") {
      publishCount(tabId, session);
      publish(tabId, "running", session.count);
    }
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
      port.postMessage(report(message.tabId, session?.phase ?? "idle", session?.count ?? 0));
      return;
    }

    const tabId = popups.get(port);
    if (tabId === undefined) return;
    if (message?.action === "start") void start(tabId, message.expectedUrl);
    if (message?.action === "stop") finish(tabId, "stopped");
    if (message?.action === "share") startShare(tabId, message.documentId);
    if (message?.action === "stop-sharing") {
      const session = sessions.get(tabId);
      if (session?.share) endShare(tabId, session, "stopped");
    }
  });
}

function report(tabId, phase, count) {
  if (phase !== "running") return { phase, count };
  const { documentId, sharing } = sessions.get(tabId);
  return { phase, count, documentId, sharing: sharing === "validating" ? "pending" : sharing };
}

function publish(tabId, phase, count = 0) {
  for (const [port, viewedTab] of popups) {
    if (viewedTab !== tabId) continue;
    try {
      port.postMessage(report(tabId, phase, count));
    } catch {
      popups.delete(port);
    }
  }
}

function finish(tabId, phase) {
  const session = sessions.get(tabId);
  if (!session) return;
  sessions.delete(tabId);
  endShare(tabId, session, "stopped");
  clearTimeout(session.startTimer);
  session.resolveRelay(null);
  session.port?.disconnect();
  publish(tabId, phase);
}

function startShare(tabId, documentId) {
  const session = sessions.get(tabId);
  if (session?.phase !== "running" || session.share || documentId !== session.documentId ||
      !documentId || documentId.length > 128 || /[^A-Za-z0-9_-]/.test(documentId)) return;

  const share = {
    id: crypto.randomUUID(),
    sequence: 0,
    lastCount: -1,
    replyDeadline: performance.now() + approvalTimeoutMs,
    replyTimer: setTimeout(() => endShare(tabId, session, "unavailable"), approvalTimeoutMs),
  };
  session.share = share;
  session.sharing = "pending";
  publish(tabId, "running", session.count);
  try {
    const port = chrome.runtime.connectNative(nativeHost);
    share.port = port;
    port.onDisconnect.addListener(() => {
      void chrome.runtime.lastError;
      if (session.share !== share) return;
      share.port = null;
      endShare(tabId, session, "unavailable");
    });
    port.onMessage.addListener((reply) => {
      if (session.share !== share || share.replyDeadline === undefined) return;
      if (shareExpired(share)) {
        endShare(tabId, session, "unavailable");
        return;
      }
      if (reply?.ok !== true) {
        endShare(tabId, session, "unavailable", false);
        return;
      }
      clearTimeout(share.replyTimer);
      share.replyDeadline = undefined;
      if (session.sharing === "pending") {
        session.sharing = "validating";
        share.expiresAt = performance.now() + shareLifetimeMs;
        share.expiryTimer = setTimeout(() => endShare(tabId, session, "unavailable"), shareLifetimeMs);
        void revalidateShare(tabId, session, share);
      } else {
        publishCount(tabId, session);
      }
    });
    port.postMessage({ type: "share", document: documentId });
  } catch {
    endShare(tabId, session, "unavailable", false);
  }
}

function shareExpired(share) {
  const now = performance.now();
  return now >= share.replyDeadline || now >= share.relayDeadline || now >= share.expiresAt;
}

async function revalidateShare(tabId, session, share) {
  try {
    const [document] = await chrome.scripting.executeScript({
      target: { tabId, documentIds: [session.documentId] },
      func: () => true,
      injectImmediately: true,
    });
    if (session.share !== share) return;
    if (shareExpired(share) || document?.frameId !== 0 ||
        document.documentId !== session.documentId || document.result !== true) {
      endShare(tabId, session, "unavailable");
      return;
    }
    // Take the baseline in the live relay after approval, including queued errors.
    share.relayDeadline = performance.now() + publishTimeoutMs;
    share.relayTimer = setTimeout(() => endShare(tabId, session, "unavailable"), publishTimeoutMs);
    session.port.postMessage({ shareId: share.id });
  } catch {
    if (session.share === share) endShare(tabId, session, "unavailable");
  }
}

function publishCount(tabId, session) {
  if (session.sharing !== "active") return;
  const share = session.share;
  if (shareExpired(share)) {
    endShare(tabId, session, "unavailable");
    return;
  }
  const count = session.count - share.baseline;
  if (share.replyDeadline !== undefined || count <= share.lastCount) return;
  share.lastCount = count;
  share.replyDeadline = performance.now() + publishTimeoutMs;
  share.replyTimer = setTimeout(() => endShare(tabId, session, "unavailable"), publishTimeoutMs);
  try {
    share.port.postMessage({ type: "publish", sequence: ++share.sequence, count });
  } catch {
    endShare(tabId, session, "unavailable", false);
  }
}

function endShare(tabId, session, status, notifyHost = true) {
  const share = session.share;
  if (!share) return;
  session.share = null;
  session.sharing = status;
  clearTimeout(share.replyTimer);
  clearTimeout(share.relayTimer);
  clearTimeout(share.expiryTimer);
  if (share.port) {
    if (notifyHost) {
      try {
        share.port.postMessage({ type: "stop" });
      } catch {
        // EOF also cancels approval and revokes an active share.
      }
    }
    share.port.disconnect();
  }
  if (sessions.get(tabId) === session) publish(tabId, "running", session.count);
}

async function start(tabId, expectedUrl) {
  if (sessions.has(tabId)) return;

  let resolveRelay;
  const relayConnected = new Promise((resolve) => { resolveRelay = resolve; });
  const session = {
    phase: "starting",
    sharing: "idle",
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
    session.documentId = connectedDocument;
    session.phase = "running";
    publish(tabId, "running", session.count);
  } catch {
    if (sessions.get(tabId) === session) finish(tabId, "failed");
  }
}

chrome.permissions.onRemoved.addListener(({ permissions }) => {
  if (!permissions?.includes("nativeMessaging")) return;
  for (const [tabId, session] of sessions) endShare(tabId, session, "unavailable");
});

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
  port.onMessage.addListener((message) => {
    if (closed || typeof message?.shareId !== "string") return;
    try {
      port.postMessage({ shareId: message.shareId, baseline: latestCount });
    } catch {
      close();
    }
  });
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
