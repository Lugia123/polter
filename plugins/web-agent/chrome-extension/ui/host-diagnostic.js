import { createChromeTransport, currentExtensionMatches, currentExtensionVersion, runProbe } from '../src/probe.js';
import { diagnoseHostRequest } from '../src/host-diagnostic.js';

const status = document.getElementById('diagnostic-result');
const fragment = window.location.hash;
let expectedFragment = fragment;
// This internal extension page is not web-accessible and has no background
// worker. The native settings button creates a fresh diagnostic tab with a
// request UUID. A direct visit without that UUID cannot issue a probe.
diagnoseHostRequest({
  fragment,
  identityMatches: currentExtensionMatches,
  extensionVersion: currentExtensionVersion,
  probe: () => runProbe(createChromeTransport()),
  reply: value => {
    // Only replace this document's fragment; no new navigation or network.
    // If the user changed the fragment while waiting, discard the answer.
    if (window.location.hash !== expectedFragment) return;
    window.history.replaceState(null, '', value);
    expectedFragment = value;
    status.textContent = value.includes(':probing:') ? '正在检测本地 Native Host…' : '检测结束，本诊断页已记录结果；是否收到请在 Polter 中确认。';
  },
});
