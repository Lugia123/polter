const site = document.getElementById("site");
const status = document.getElementById("status");
const startButton = document.getElementById("start");
const stopButton = document.getElementById("stop");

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

function render(phase, count) {
  status.textContent = phase === "running" ? `正在检查。错误次数（供参考）${count}。` : messages[phase];
  startButton.hidden = !["idle", "starting", "stopped", "failed"].includes(phase);
  startButton.disabled = phase === "starting";
  stopButton.hidden = !["running", "stopping"].includes(phase);
  stopButton.disabled = phase === "stopping";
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
    port.onMessage.addListener(({ phase, count }) => render(phase, count));
    port.onDisconnect.addListener(() => render("disconnected"));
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
  } catch {
    render("disconnected");
  }
}

void openPanel();
