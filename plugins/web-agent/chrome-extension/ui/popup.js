import { bindPageMarker } from '../src/page-marker.js';

bindPageMarker({
  browser: globalThis.chrome,
  showButton: document.getElementById('mark-page'),
  removeButton: document.getElementById('unmark-page'),
  status: document.getElementById('marker-status'),
});
