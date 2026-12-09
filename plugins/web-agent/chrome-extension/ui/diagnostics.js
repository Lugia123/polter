import { bindProbeButton, createChromeTransport, describeProbeStart, describeProbeResult, currentExtensionMatches } from '../src/probe.js';

const button = document.getElementById('probe-button');
const status = document.getElementById('probe-status');
const detail = document.getElementById('probe-detail');
const extension = document.getElementById('extension-status');
const time = document.getElementById('probe-time');
function render(result) {
  status.textContent = result.label;
  status.dataset.state = result.state;
  detail.textContent = result.detail;
}
bindProbeButton({
  button,
  transport: createChromeTransport(),
  onStart() {
    button.disabled = true;
    time.textContent = '检测时间：检测中';
    extension.textContent = currentExtensionMatches()
      ? 'Chrome 扩展：当前运行的扩展 ID 匹配'
      : 'Chrome 扩展：未确认（当前环境或 ID 不匹配）';
    render(describeProbeStart());
  },
  onResult(result) {
    render(describeProbeResult(result));
    time.textContent = `检测时间：${new Date().toLocaleString()}`;
    button.disabled = false;
  },
});
