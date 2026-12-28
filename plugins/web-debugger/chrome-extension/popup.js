const site = document.getElementById("site");
const status = document.getElementById("status");
const startButton = document.getElementById("start");
const stopButton = document.getElementById("stop");
const sharingStatus = document.getElementById("sharing");
const shareButton = document.getElementById("share");
const stopSharingButton = document.getElementById("stop-sharing");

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
    let requesting = false;
    let connected = true;
    function renderState() {
      render(state.phase, state.count, requesting ? "requesting" : state.sharing);
    }
    port.onMessage.addListener((report) => {
      state = report;
      renderState();
    });
    port.onDisconnect.addListener(() => {
      connected = false;
      render("disconnected");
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
