import { createServer } from 'node:http';
import { createHash, randomUUID } from 'node:crypto';
import { pathToFileURL } from 'node:url';
import { expandReview } from './git-review.js';
import { createGeminiDriver, validTab, sameTab } from './driver-applescript.js';

export const MODEL = 'gemini-web';
const MAX_REQUEST_BYTES = 4 * 1024 * 1024;
export const MAX_PROMPT_CHARS = 8192;
const MAX_SYSTEM_CHARS = 2000;
const MAX_CONVERSATIONS = 8;
const statuses = {
  'no-tab': 503, 'wrong-browser-instance': 503, 'tab-lost': 502, 'not-logged-in': 401, blocked: 429, busy: 429,
  timeout: 504, 'empty-message': 400, 'page-changed': 502,
};

function send(res, status, payload) {
  res.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8' });
  res.end(JSON.stringify(payload));
}
function error(res, status, code) {
  const payload = { error: {
    message: code, type: status === 429 ? 'rate_limit_error' :
      status >= 500 ? 'server_error' : 'invalid_request_error', param: null, code,
  } };
  if (res.headersSent) {
    if (!res.writableEnded) res.end(event(payload));
  } else {
    send(res, status, payload);
  }
}

function event(payload) {
  return `data: ${JSON.stringify(payload)}\n\n`;
}

function streamCompletion(res, metadata, text) {
  res.writeHead(200, {
    'Content-Type': 'text/event-stream',
    'Cache-Control': 'no-cache',
    'Connection': 'keep-alive',
  });
  const chunk = (delta, finish_reason = null) => event({
    ...metadata, object: 'chat.completion.chunk',
    choices: [{ index: 0, delta, finish_reason }],
  });
  res.write(chunk({role: 'assistant'}));
  res.write(chunk({content: text}));
  res.write(chunk({}, 'stop'));
  res.end('data: [DONE]\n\n');
}

// Codex 0.174 sends a thread-id/session-id on its HTTP Responses requests.
// Do not derive a conversation identity from prompt text or per-request ids.
function responsesRequest(body, headers) {
  if (body?.stream !== true) return {error: 'stream-required'};
  const identity = headers['thread-id'] ?? headers['session-id'];
  if (typeof identity !== 'string' ||
      !/^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i.test(identity)) {
    return {error: 'missing-session-identity'};
  }
  // Only accept a final, single ordinary user text item. In particular, don't
  // fall back to an older question on tool-output or context-only continuations.
  if (!Array.isArray(body.input)) return {error: 'empty-message'};
  const item = body.input.at(-1);
  if (item?.type !== 'message' || item.role !== 'user' ||
      !Array.isArray(item.content) || item.content.length !== 1 ||
      item.content[0]?.type !== 'input_text') return {error: 'unsupported-input'};
  const prompt = item.content[0].text;
  if (typeof prompt !== 'string' || !prompt.trim()) return {error: 'empty-message'};
  // Generated user-role context is not a question. Reject mixed items too.
  if (/<\/?(?:environment_context|user_instructions|INSTRUCTIONS|developer_instructions|system-reminder|skill|permissions instructions)\b/i.test(prompt) ||
      /#\s*AGENTS\.md instructions\b/i.test(prompt)) return {error: 'unsupported-input'};
  if (prompt.length > MAX_PROMPT_CHARS) return {error: 'prompt-too-large'};
  return {prompt, key: 'responses:' + identity.toLowerCase()};
}

function streamResponse(res, text) {
  const response = {
    id: 'resp_' + randomUUID(), object: 'response', created_at: Math.floor(Date.now() / 1000),
    model: MODEL, status: 'completed', output: [],
  };
  const item = {
    type: 'message', id: 'msg_' + randomUUID(), role: 'assistant', status: 'completed',
    content: [{type: 'output_text', text, annotations: []}],
  };
  response.output.push(item);
  res.writeHead(200, {
    'Content-Type': 'text/event-stream', 'Cache-Control': 'no-cache', 'Connection': 'keep-alive',
  });
  // Codex consumes the completed message and response id. Text is data only,
  // including when a webpage happens to print something resembling a tool call.
  const frame = (type, data) => 'event: ' + type + '\n' + event({type, ...data});
  res.write(frame('response.output_item.done', {output_index: 0, item, sequence_number: 0}));
  res.end(frame('response.completed', {response, sequence_number: 1}));
}

// Prioritize the current question, include a short system section if it fits,
// and retain the newest contiguous suffix of history within the prompt budget.
export function mergeMessages(messages) {
  if (!Array.isArray(messages)) return {error: 'empty-message'};
  const currentIndex = messages.findLastIndex(message => message?.role === 'user');
  const current = messages[currentIndex]?.content;
  if (typeof current !== 'string' || !current.trim()) return {error: 'empty-message'};

  const systems = [];
  const history = [];
  for (const [index, message] of messages.entries()) {
    if (typeof message?.content !== 'string' || !message.content.trim()) continue;
    if (message.role === 'system') systems.push(message.content);
    else if (index < currentIndex && (message.role === 'user' || message.role === 'assistant')) {
      history.push(`[${message.role === 'user' ? '用户' : '助手'}] ${message.content}`);
    }
  }
  if (current.length > MAX_PROMPT_CHARS) return {error: 'prompt-too-large'};
  const labeledQuestion = '[当前问题]\n' + current;
  // A question that fills the budget by itself must not be rejected or cut
  // just to make room for the label.
  const question = labeledQuestion.length <= MAX_PROMPT_CHARS ? labeledQuestion : current;
  const systemSection = systems.length ? '[系统]\n' + systems.join('\n') + '\n' : '';
  const droppedSystem = systemSection.length > MAX_SYSTEM_CHARS ||
    systemSection.length + question.length > MAX_PROMPT_CHARS ? systemSection.length : 0;
  const system = droppedSystem ? '' : systemSection;
  const required = system.length + question.length;

  let start = history.length;
  let length = required + '[历史]\n'.length;
  while (start > 0 && length + history[start - 1].length + 1 <= MAX_PROMPT_CHARS) {
    length += history[--start].length + 1;
  }
  const retained = start < history.length ? '[历史]\n' + history.slice(start).join('\n') + '\n' : '';
  return {prompt: system + retained + question, dropped: start, droppedSystem};
}

export function createShim(driver = createGeminiDriver(), {closeTab = driver.closeTab, reviewOptions = {}} = {}) {
  let pending = false;
  const conversations = new Map();
  return createServer(async (req, res) => {
    // A browser website must not be able to trigger the logged-in page.
    if (req.headers.origin || req.headers['sec-fetch-site']) return error(res, 403, 'browser-request');
    if (req.method === 'GET' && req.url === '/v1/models') {
      return send(res, 200, { data: [{ id: MODEL, object: 'model' }] });
    }
    const responses = req.url === '/v1/responses';
    if (req.method !== 'POST' || (!responses && req.url !== '/v1/chat/completions')) {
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
        for await (const chunk of req.iterator({destroyOnReturn: false})) {
          size += chunk.length;
          if (size > MAX_REQUEST_BYTES) {
            // Stop buffering but drain the request so the client receives 413.
            req.resume();
            return error(res, 413, 'request-too-large');
          }
          chunks.push(chunk);
        }
        body = JSON.parse(Buffer.concat(chunks).toString('utf8'));
      } catch {
        return error(res, 400, 'invalid-json');
      }
      let merged, key, current;
      if (responses) {
        merged = responsesRequest(body, req.headers);
        if (merged.error) return error(res, 400, merged.error);
        key = merged.key;
        current = merged.prompt;
      } else {
        merged = mergeMessages(body?.messages);
        if (merged.error) return error(res, 400, merged.error);
        if (merged.droppedSystem) console.warn(`[gemini-shim] dropped system section (${merged.droppedSystem} UTF-16 units)`);
        if (merged.dropped) console.warn(`[gemini-shim] dropped ${merged.dropped} oldest history entries (prompt limit: ${MAX_PROMPT_CHARS})`);
        current = body.messages.findLast(message => message?.role === 'user')?.content;
        const first = body.messages.find(message => message?.role === 'user')?.content;
        if (typeof first !== 'string' || !first.trim()) return error(res, 400, 'empty-message');
        key = createHash('sha256').update(first).digest('hex');
      }
      if (/^WEB-REVIEW\b/.test(current)) {
        const review = expandReview(current, {...reviewOptions, maxChars: MAX_PROMPT_CHARS});
        if (review.error) return error(res, 400, review.error);
        merged.prompt = review.prompt;
      }
      const target = conversations.get(key) ?? null;
      const result = await driver(merged.prompt, {tab: target});
      if (typeof result?.error === 'string') return error(res, statuses[result.error] ?? 502, result.error);
      if (typeof result?.text !== 'string') return error(res, 502, 'driver-error');
      const tab = result.tab;
      // No key may claim a different owned tab or another key's conversation.
      if (!validTab(tab) || (target ? !sameTab(tab, target) || tab.conversationUrl !== target.conversationUrl
        : [...conversations.values()].some(existing => sameTab(existing, tab) || existing.conversationUrl === tab.conversationUrl))) {
        return error(res, 502, target ? 'tab-lost' : 'new-conversation-failed');
      }
      conversations.delete(key);
      conversations.set(key, tab);
      if (conversations.size > MAX_CONVERSATIONS) {
        const oldest = conversations.keys().next().value;
        const evicted = conversations.get(oldest);
        conversations.delete(oldest);
        // The driver independently verifies that this is still its own tab.
        if (!await closeTab?.(evicted)) console.warn('[gemini-shim] evicted tab could not be verified/closed');
      }
      if (responses) return streamResponse(res, result.text);
      const metadata = {
        id: 'chatcmpl-' + randomUUID(),
        created: Math.floor(Date.now() / 1000), model: MODEL,
      };
      // The page returns a whole answer. Defer SSE headers until success so
      // driver errors retain their original HTTP status and JSON error shape.
      if (body.stream === true) return streamCompletion(res, metadata, result.text);
      send(res, 200, {
        ...metadata, object: 'chat.completion',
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
  if (!Number.isInteger(port) || port < 0 || port > 65535) throw new Error('Invalid PORT');
  const server = listen(createShim(), port);
  server.on('listening', () => console.log(`Gemini shim: http://127.0.0.1:${server.address().port}/v1`));
}
