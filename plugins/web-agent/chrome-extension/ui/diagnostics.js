import { bindProbeButton, createChromeTransport, describeProbeStart, describeProbeResult } from '../src/probe.js';

const button = document.getElementById('probe-button');
const status = document.getElementById('probe-status');
const detail = document.getElementById('probe-detail');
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
    render(describeProbeStart());
  },
  onResult(result) {
    render(describeProbeResult(result));
    button.disabled = false;
  },
});
