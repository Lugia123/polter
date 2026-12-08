import { createServer } from 'node:http';
import { randomUUID } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { driveGemini } from './driver-applescript.js';

export const MODEL = 'gemini-web';
const statuses = {
  'no-tab': 503, 'not-logged-in': 401, blocked: 429, busy: 429,
  timeout: 504, 'empty-message': 400, 'page-changed': 502,
};

function send(res, status, payload) {
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(payload));
}
function error(res, status, code) {
  send(res, status, { error: {
    message: code, type: status === 429 ? 'rate_limit_error' :
      status >= 500 ? 'server_error' : 'invalid_request_error', param: null, code,
  } });
}

export function createShim(driver = driveGemini) {
  let pending = false;
  return createServer(async (req, res) => {
    // A browser website must not be able to trigger the logged-in page.
    if (req.headers.origin || req.headers['sec-fetch-site']) return error(res, 403, 'browser-request');
    if (req.method === 'GET' && req.url === '/v1/models') {
      return send(res, 200, { data: [{ id: MODEL, object: 'model' }] });
    }
    if (req.method !== 'POST' || req.url !== '/v1/chat/completions') {
      return error(res, 404, 'not-found');
    }
    if (pending) return error(res, 429, 'busy');
    pending = true;
    try {
      if (!/^application\/json(?:\s*;|$)/i.test(req.headers['content-type'] ?? '')) {
        return error(res, 415, 'invalid-content-type');
      }
      let body;
      try {
        let size = 0;
        const chunks = [];
        for await (const chunk of req) {
          size += chunk.length;
          if (size > 65536) return error(res, 413, 'request-too-large');
          chunks.push(chunk);
        }
        body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      } catch {
        return error(res, 400, 'invalid-json');
      }
      const prompt = Array.isArray(body?.messages) &&
        body.messages.findLast(message => message?.role === 'user')?.content;
      if (typeof prompt !== 'string' || !prompt.trim()) return error(res, 400, 'empty-message');
      if (body.stream === true) return error(res, 400, 'stream-not-supported');
      const result = await driver(prompt);
      if (typeof result?.error === 'string') return error(res, statuses[result.error] ?? 502, result.error);
      if (typeof result?.text !== 'string') return error(res, 502, 'driver-error');
      send(res, 200, {
        id: 'chatcmpl-' + randomUUID(), object: 'chat.completion',
        created: Math.floor(Date.now() / 1000), model: MODEL,
        choices: [{ index: 0, message: { role: 'assistant', content: result.text }, finish_reason: 'stop' }],
      });
    } catch {
      error(res, 502, 'driver-error');
    } finally {
      pending = false;
    }
  });
}

export function listen(server, port = 8731) {
  return server.listen(port, '127.0.0.1');
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const port = Number(process.env.PORT ?? 8731);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid PORT');
  listen(createShim(), port).on('listening', () => console.log(`Gemini shim: http://127.0.0.1:${port}/v1`));
}
