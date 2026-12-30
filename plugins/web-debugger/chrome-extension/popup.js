const site = document.getElementById("site");
const status = document.getElementById("status");
const startButton = document.getElementById("start");
const stopButton = document.getElementById("stop");
const sharingStatus = document.getElementById("sharing");
const shareButton = document.getElementById("share");
const stopSharingButton = document.getElementById("stop-sharing");
const debugStatus = document.getElementById("debug-status");
const debugStart = document.getElementById("debug-start");
const debugStop = document.getElementById("debug-stop");
const debugShare = document.getElementById("debug-share");
const debugObserve = document.getElementById("debug-observe");
const debugInteract = document.getElementById("debug-interact");
const debugAttach = document.getElementById("debug-attach");
const debugScreenshot = document.getElementById("debug-screenshot");
const debugConfirmation = document.getElementById("debug-confirmation");
const debugSelection = document.getElementById("debug-selection");
const debugViewport = document.getElementById("debug-viewport");
const selectControl = document.getElementById("debug-select-control");
const regionFields = document.getElementById("debug-region");
const suggestedRegion = document.getElementById("debug-suggested-region");
const coordinates = ["left", "top", "right", "bottom"].map((side) => document.getElementById(`debug-${side}`));
const debugAccept = document.getElementById("debug-accept");
const debugDecline = document.getElementById("debug-decline");
const debugPreview = document.getElementById("debug-preview");

const messages = {
  opening: "正在打开…",
  idle: "可以开始检查。",
  starting: "正在开始检查…",
  stopping: "正在停止检查…",
  stopped: "已停止检查。",
  unavailable: "请打开一个网页，再打开此面板。",
  ended: "检查已结束。请重新打开此面板。",
  failed: "未能开始检查。请重试。",
  disconnected: "连接已中断。请重新打开此面板。",
};

const sharingMessages = {
  requesting: "等待浏览器授权…",
  pending: "请在 Polter 确认分享。",
  active: "正在向 Polter 分享错误次数。",
  denied: "未获浏览器授权。",
  unavailable: "分享未获确认或连接已中断。",
  stopped: "已停止分享。",
};

function render(phase, count, sharing) {
  status.textContent = phase === "running" ? `正在检查。错误次数（供参考）${count}。` : messages[phase];
  startButton.hidden = !["idle", "starting", "stopped", "failed"].includes(phase);
  startButton.disabled = phase === "starting";
  stopButton.hidden = !["running", "stopping"].includes(phase);
  stopButton.disabled = phase === "stopping";
  const sharingText = phase === "running" ? sharingMessages[sharing] : undefined;
  sharingStatus.hidden = !sharingText;
  sharingStatus.textContent = sharingText ?? "";
  shareButton.hidden = phase !== "running" || ["requesting", "pending", "active"].includes(sharing);
  stopSharingButton.hidden = phase !== "running" || !["pending", "active"].includes(sharing);
}

async function openPanel() {
  render("opening");
  try {
    const [tab] = await chrome.tabs.query({ active: true, currentWindow: true });
    const url = tab?.url && new URL(tab.url);
    if (!url || !["http:", "https:"].includes(url.protocol) || tab.id === undefined) {
      site.textContent = "当前页面";
      render("unavailable");
      return;
    }

    site.textContent = url.host;
    const port = chrome.runtime.connect({ name: "popup" });
    let state;
    let debugState;
    let requestingDebugShare = false;
    let previewRequest = 0;
    let debugNotice;
    let selectionId;
    let selected = false;
    let confirming = false;
    let drag;

    let requesting = false;
    let connected = true;
    function renderState() {
      render(state.phase, state.count, requesting ? "requesting" : state.sharing);
      renderDebug();
    }
    function clearPreview() {
      previewRequest++;
      debugPreview.hidden = true;
      debugPreview.removeAttribute("src");
    }

    function selectedCrop(region) {
      const crop = coordinates.map((input) => input.valueAsNumber);
      const [width, height] = region.viewport;
      return crop.every(Number.isInteger) && crop[0] >= 0 && crop[1] >= 0 &&
        crop[2] <= width && crop[3] <= height && crop[0] < crop[2] && crop[1] < crop[3] ? crop : null;
    }

    function diagramScale([width, height]) {
      return Math.min(debugViewport.width / width, debugViewport.height / height);
    }

    function updateSelection(confirmation) {
      if (selectionId !== confirmation?.id) {
        selectionId = confirmation?.id;
        selected = false;
        drag = undefined;
        for (const input of coordinates) input.value = "";
      }
      debugSelection.hidden = !confirmation;
      if (!confirmation) return;
      const { control, region } = confirmation;
      const viewport = control?.viewport ?? region.viewport;
      if (region) {
        coordinates.forEach((input, index) => { input.max = viewport[index % 2]; });
      }
      selectControl.hidden = !control;
      selectControl.disabled = selected;
      regionFields.hidden = !region;
      suggestedRegion.hidden = !region?.suggestedCrop;
      const crop = region ? selectedCrop(region) : null;
      debugAccept.disabled = confirming || (control ? !selected : !crop);
      debugDecline.disabled = confirming;
      const context = debugViewport.getContext("2d");
      const scale = diagramScale(viewport);
      context.clearRect(0, 0, debugViewport.width, debugViewport.height);
      context.strokeStyle = getComputedStyle(debugViewport).color;
      context.strokeRect(0, 0, viewport[0] * scale, viewport[1] * scale);
      const rect = control?.rect ?? (crop && [crop[0], crop[1], crop[2] - crop[0], crop[3] - crop[1]]);
      if (rect) {
        context.fillStyle = "rgba(40, 135, 240, 0.24)";
        context.fillRect(...rect.map((n) => n * scale));
        context.strokeStyle = "#2787ed";
        context.strokeRect(...rect.map((n) => n * scale));
      }
    }

    function renderDebug() {
      const available = connected && state?.phase === "running" && Boolean(debugState);
      const active = available && debugState.phase === "active";
      const confirmation = active && debugState.confirmation;
      debugStart.hidden = !available || ["active", "starting"].includes(debugState.phase);
      debugStop.hidden = !available || !["active", "starting"].includes(debugState.phase);
      debugShare.hidden = !active || Boolean(debugState.sharing);
      debugShare.disabled = requestingDebugShare;
      for (const button of [debugObserve, debugAttach, debugInteract]) {
        button.hidden = debugShare.hidden;
        button.disabled = requestingDebugShare;
      }
      debugScreenshot.hidden = !active || Boolean(confirmation) || debugState.scope === "interact";
      debugStatus.hidden = !available || (debugState.phase === "idle" && !debugNotice);
      if (available) {
        debugStatus.textContent = debugNotice ?? ({
          starting: "正在开启调试…",
          active: ({
            stats: {
              active: "正在向 Polter 分享页面统计。",
              pending: "请在 Polter 确认分享页面统计。",
            },
            attach: {
              active: ({
                observe: "Polter 已获只读诊断权限。",
                control: "Polter 已获断点、执行控制和只读诊断权限。",
                interact: "Polter 可请求点击或输入。每次操作都需要确认。",
              })[debugState.scope],
              pending: "请在 Polter 确认本次授权。",
            },
          }[debugState.shareKind]?.[debugState.sharing] ?? "已授权调试此页。"),
          unavailable: "无法开启调试。请确认扩展权限并关闭 Chrome 开发者工具后重试。",
          detached: "调试已断开。关闭 Chrome 开发者工具后，可重新授权。",
        }[debugState.phase] ?? "");
      }
      debugConfirmation.hidden = !confirmation;
      debugAccept.hidden = !confirmation;
      debugDecline.hidden = !confirmation;
      if (confirmation) {
        const { action, control } = confirmation;
        debugConfirmation.textContent = action === "screenshot" ? "拖动或输入坐标选择区域，再确认本地脱敏截图。"
          : action === "click" ? `允许点击 ${control.tag} (${control.type}) ${control.selector}？`
          : `允许向 ${control.tag} (${control.type}) ${control.selector} 输入文本？`;
      } else {
        debugConfirmation.textContent = "";
      }
      updateSelection(confirmation);
      if (!active) clearPreview();
    }

    port.onMessage.addListener((report) => {
      if (report.type === "debug-state") {
        if (report.grant !== debugState?.grant) clearPreview();
        debugState = report;
        debugNotice = undefined;
        renderDebug();
        return;
      }
      if (report.documentId !== state?.documentId) clearPreview();
      state = report;
      renderState();
    });
    port.onDisconnect.addListener(() => {
      connected = false;
      render("disconnected");
      renderDebug();
    });
    port.postMessage({ action: "view", tabId: tab.id });

    function act(action, pending) {
      render(pending);
      try {
        port.postMessage(action === "start" ? { action, expectedUrl: tab.url } : { action });
      } catch {
        render("disconnected");
      }
    }

    function debugScope() {
      return { tabId: tab.id, documentId: state.documentId, grant: debugState.grant };
    }

    debugStart.addEventListener("click", () => {
      port.postMessage({ action: "debug-start", documentId: state.documentId });
    });
    debugStop.addEventListener("click", () => port.postMessage({ action: "debug-stop" }));
    async function authorizeDebug(action, attachScope) {
      if (requestingDebugShare || debugState?.phase !== "active") return;
      const scope = debugScope();
      requestingDebugShare = true;
      renderDebug();
      let granted = false;
      try {
        granted = await chrome.permissions.request({ permissions: ["nativeMessaging"] });
      } catch {
        // Sharing is optional.
      }
      requestingDebugShare = false;
      if (connected && debugState.grant === scope.grant && state.documentId === scope.documentId) {
        if (granted) port.postMessage({ action, ...scope, scope: attachScope });
        else debugNotice = "未获 Chrome 分享权限。";
      }
      renderDebug();
    }
    debugShare.addEventListener("click", () => { void authorizeDebug("debug-share").catch(() => {}); });
    for (const [button, scope] of [[debugObserve, "observe"], [debugAttach, "control"], [debugInteract, "interact"]]) {
      button.addEventListener("click", () => { void authorizeDebug("debug-attach", scope).catch(() => {}); });
    }
    debugScreenshot.addEventListener("click", () => {
      clearPreview();
      void chrome.runtime.sendMessage({ type: "debug-run", action: "screenshot", ...debugScope() }).catch(() => {});
    });

    selectControl.addEventListener("click", (event) => {
      if (!event.isTrusted || !debugState?.confirmation?.control) return;
      selected = true;
      updateSelection(debugState.confirmation);
    });

    function setCrop(values) {
      coordinates.forEach((input, index) => { input.value = values[index]; });
      updateSelection(debugState.confirmation);
    }

    suggestedRegion.addEventListener("click", (event) => {
      const crop = debugState?.confirmation?.region?.suggestedCrop;
      if (event.isTrusted && crop) setCrop(crop);
    });
    for (const input of coordinates) {
      input.addEventListener("input", (event) => {
        if (event.isTrusted && debugState?.confirmation?.region) updateSelection(debugState.confirmation);
      });
    }
    function diagramPoint(event, viewport) {
      const bounds = debugViewport.getBoundingClientRect();
      const scale = diagramScale(viewport);
      return [
        Math.round((event.clientX - bounds.left) * debugViewport.width / bounds.width / scale),
        Math.round((event.clientY - bounds.top) * debugViewport.height / bounds.height / scale),
      ].map((n, index) => Math.max(0, Math.min(n, viewport[index])));
    }
    debugViewport.addEventListener("pointerdown", (event) => {
      const region = debugState?.confirmation?.region;
      if (!event.isTrusted || !region || event.button !== 0) return;
      drag = { pointer: event.pointerId, start: diagramPoint(event, region.viewport) };
      debugViewport.setPointerCapture(event.pointerId);
      setCrop([...drag.start, ...drag.start]);
    });
    function moveCrop(event) {
      const region = debugState?.confirmation?.region;
      if (!event.isTrusted || !region || event.pointerId !== drag?.pointer) return;
      const [x, y] = diagramPoint(event, region.viewport);
      const [startX, startY] = drag.start;
      setCrop([Math.min(x, startX), Math.min(y, startY), Math.max(x, startX), Math.max(y, startY)]);
    }
    debugViewport.addEventListener("pointermove", moveCrop);
    debugViewport.addEventListener("pointerup", (event) => { moveCrop(event); drag = undefined; });
    debugViewport.addEventListener("pointercancel", () => {
      drag = undefined;
      if (debugState?.confirmation?.region) setCrop(["", "", "", ""]);
    });

    async function confirmDebug(approved) {
      const confirmation = debugState?.confirmation;
      if (!confirmation || confirming) return;
      const crop = confirmation.region && selectedCrop(confirmation.region);
      if (approved && (drag || (confirmation.control ? !selected : !crop))) return;
      clearPreview();
      const request = previewRequest;
      const scope = debugScope();
      confirming = true;
      updateSelection(confirmation);
      try {
        const result = await chrome.runtime.sendMessage({
          type: "debug-confirm", id: confirmation.id, approved, selected, crop, ...scope,
        });
        if (!connected || request !== previewRequest || debugState.grant !== scope.grant ||
            state.documentId !== scope.documentId) return;
        if (approved && !result?.ok) {
          debugNotice = "未能完成本次操作。";
          renderDebug();
        }
        if (approved && confirmation.action === "screenshot" &&
            result?.ok && result.preview?.format === "png" &&
            /^[A-Za-z0-9+/]+={0,2}$/.test(result.preview.data)) {
          debugPreview.src = `data:image/png;base64,${result.preview.data}`;
          debugPreview.hidden = false;
        }
      } finally {
        confirming = false;
        updateSelection(debugState?.confirmation);
      }
    }

    debugAccept.addEventListener("click", (event) => {
      if (event.isTrusted) void confirmDebug(true).catch(() => {});
    });
    debugDecline.addEventListener("click", () => { void confirmDebug(false).catch(() => {}); });
    window.addEventListener("pagehide", clearPreview);

    startButton.addEventListener("click", () => act("start", "starting"));
    stopButton.addEventListener("click", () => act("stop", "stopping"));
    shareButton.addEventListener("click", async () => {
      if (requesting || state?.phase !== "running") return;
      const { documentId } = state;
      requesting = true;
      renderState();
      let granted = false;
      try {
        granted = await chrome.permissions.request({ permissions: ["nativeMessaging"] });
      } catch {
        // Local inspection remains available if the browser cannot grant access.
      }
      requesting = false;
      if (!connected) return;
      if (state.phase !== "running" || state.documentId !== documentId) {
        renderState();
        return;
      }
      if (granted) {
        render(state.phase, state.count, "pending");
        try {
          port.postMessage({ action: "share", documentId });
        } catch {
          render("disconnected");
        }
      } else {
        state.sharing = "denied";
        renderState();
      }
    });
    stopSharingButton.addEventListener("click", () => {
      try {
        port.postMessage({ action: "stop-sharing" });
      } catch {
        render("disconnected");
      }
    });
  } catch {
    render("disconnected");
  }
}

void openPanel();
