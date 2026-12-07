import { bindPageMarker } from '../src/page-marker.js';

bindPageMarker({
  browser: globalThis.chrome,
  showButton: document.getElementById('mark-page'),
  removeButton: document.getElementById('unmark-page'),
  status: document.getElementById('marker-status'),
});

import { bindPageBridge } from '../src/page-bridge.js';

bindPageBridge({
  browser: globalThis.chrome,
  sendButton: document.getElementById('bridge-send'),
  captureButton: document.getElementById('bridge-capture'),
  message: document.getElementById('bridge-message'),
  result: document.getElementById('bridge-result'),
  status: document.getElementById('bridge-status'),
  candidates: document.getElementById('bridge-candidates'),
});
