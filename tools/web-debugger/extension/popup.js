"use strict";

const PAGE = "http://127.0.0.1:18765/";
const actions = ["grant", "revoke", "dom", "screenshot", "report"];
const controls = Object.fromEntries(actions.map((action) => [action, document.getElementById(action)]));
const status = document.getElementById("status");
const evidence = document.getElementById("evidence");
const preview = document.getElementById("preview");
let eligible = false;
let idleNotice = "请打开普通窗口中的实验首页。";
let state = { phase: "unbound" };
let pending;
let sequence = 0;

function clearPreview() {
  preview.hidden = true;
  preview.removeAttribute("src");
}

function render() {
  controls.grant.disabled = !eligible || state.phase !== "idle" || Boolean(pending);
  controls.revoke.disabled = !["starting", "ready"].includes(state.phase);
  controls.dom.disabled = state.phase !== "ready" || Boolean(pending);
  controls.screenshot.disabled = controls.dom.disabled;
  controls.report.disabled = controls.dom.disabled || !state.requestId || state.reportSent;
  const signals = [];
  if (state.requestId) signals.push("HTTP 422 · " + state.requestId);
  if (state.jsError) signals.push("JS_ERROR");
  if (state.breakpoint) signals.push("断点已命中并恢复");
  evidence.textContent = signals.join(" · ");
}

const port = chrome.runtime.connect({ name: "p0-popup" });
port.onMessage.addListener((message) => {
  if (message.state) {
    const previous = state.phase;
    state = message.state;
    if (state.phase !== "ready") clearPreview();
    if (state.phase === "stopping" || (state.phase === "idle" && previous !== "unbound")) {
      pending = undefined;
      status.textContent = "";
    }
    if (state.phase !== previous || previous === "unbound") {
      const notices = {
        idle: idleNotice,
        busy: "其他标签页有调试会话。",
        starting: "正在授权。",
        ready: "调试已授权。请在页面点击一次保存。",
        stopping: "正在断开。",
      };
      status.textContent = state.phase === "idle" && !eligible
        ? idleNotice : state.notice || notices[state.phase];
    }
  } else if (pending && pending.id === message.id) {
    if (message.error) status.textContent = message.error;
    switch (pending.action) {
      case "dom":
        if (message.dom) status.textContent = "按钮数 " + message.dom.buttons;
        break;
      case "screenshot":
        if (message.screenshot && state.phase === "ready") {
          preview.src = "data:image/png;base64," + message.screenshot;
          preview.hidden = false;
          status.textContent = "截图仅在此预览。";
        }
        break;
      case "report":
        if (message.ack) status.textContent = "本机宿主已确认 " + message.ack;
        break;
    }
    pending = undefined;
  }
  render();
});

port.onDisconnect.addListener(() => {
  pending = undefined;
  state = { phase: "unbound" };
  clearPreview();
  status.textContent = "扩展连接已结束，请重新打开弹窗。";
  render();
});

for (const action of actions) {
  controls[action].addEventListener("click", () => {
    if (controls[action].disabled) return;
    if (action === "screenshot" || action === "revoke") clearPreview();
    pending = { action, id: ++sequence };
    status.textContent = "正在处理。";
    render();
    port.postMessage(pending);
  });
}

window.addEventListener("pagehide", clearPreview);
chrome.tabs.query({ active: true, currentWindow: true }).then(([tab]) => {
  if (Number.isInteger(tab?.id)) {
    const usableTab = tab.incognito === false && (!tab.pendingUrl || tab.pendingUrl === PAGE);
    eligible = usableTab && tab.url === PAGE;
    if (eligible) {
      idleNotice = "等待授权。";
    } else if (usableTab && !tab.url) {
      idleNotice = "无法读取当前标签页地址。请从 Chrome 工具栏手动点击扩展图标，授予 activeTab 权限。";
    }
    port.postMessage({ action: "bind", tabId: tab.id });
  } else {
    status.textContent = "无法确认当前标签页。";
  }
}).catch(() => {
  status.textContent = "无法确认当前标签页。";
});
