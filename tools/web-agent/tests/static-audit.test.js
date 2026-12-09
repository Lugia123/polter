import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readFileSync, readdirSync, statSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  COMPONENT_VERSION,
  EXTENSION_ID,
  HOST_NAME,
  HOST_STATUS,
  PROTOCOL_VERSION,
  VERSION_PATTERN,
} from '../../../plugins/web-agent/chrome-extension/src/probe.js';

const ROOT = fileURLToPath(new URL('../../../plugins/web-agent/chrome-extension/', import.meta.url));
const EXCLUDED_DIRS = new Set(['tests', 'docs', 'node_modules', 'zig-out', 'zig-cache', '.zig-cache']);
const TEXT_EXTENSIONS = new Set(['.js', '.html', '.css', '.json', '.md', '.zig']);
const SLASH = String.fromCharCode(47);
const BACKSLASH = String.fromCharCode(92);
const MAC_ABSOLUTE_PREFIX = `${SLASH}Users${SLASH}`;
const LINUX_ABSOLUTE_PREFIX = `${SLASH}home${SLASH}`;
const WINDOWS_ABSOLUTE_PREFIX = `C:${BACKSLASH}`;

function walk(dir, files = []) {
  for (const name of readdirSync(dir).sort()) {
    if (name.startsWith('.') || EXCLUDED_DIRS.has(name)) continue;
    const full = path.join(dir, name);
    if (statSync(full).isDirectory()) {
      walk(full, files);
    } else if (TEXT_EXTENSIONS.has(path.extname(full))) {
      files.push(full);
    }
  }
  return files;
}

function read(relativePath) {
  return readFileSync(path.join(ROOT, relativePath), 'utf8');
}

function relative(files) {
  return files.map((file) => path.relative(ROOT, file));
}

const runtimeFiles = walk(ROOT).filter(
  (file) => path.relative(ROOT, file) !== 'README.md',
);
const documentationFiles = walk(ROOT).filter(
  (file) => path.relative(ROOT, file) === 'README.md',
);

function runtimeText() {
  return runtimeFiles
    .map((file) => `\n--- ${path.relative(ROOT, file)} ---\n${readFileSync(file, 'utf8')}`)
    .join('\n');
}

function filesMatching(pattern) {
  return relative(runtimeFiles.filter((file) => pattern.test(readFileSync(file, 'utf8'))));
}

// Keep allowlisted paths in the same platform syntax as path.relative.
function assertMarkerFileAllowlist(matches, paths = path) {
  const marker = paths.join('src', 'page-marker.js');
  const bridge = paths.join('src', 'page-bridge.js');
  const probe = paths.join('src', 'probe.js');
  const popup = paths.join('ui', 'popup.js');
  assert.deepEqual(matches(/https?:\/\//), [bridge, marker]);
  assert.deepEqual(matches(/\b(?:executeScript|tabs\.query)\b/), [bridge, marker]);
  assert.deepEqual(matches(/\bglobalThis\.chrome\b/).filter(f => f !== probe), [popup]);
}

test('marker allowlist uses matching macOS/POSIX and Windows path semantics', () => {
  for (const [paths, root, files] of [
    [path.posix, '/fixture', ['/fixture/src/page-bridge.js', '/fixture/src/page-marker.js', '/fixture/src/probe.js', '/fixture/ui/popup.js']],
    [path.win32, 'C:\\fixture', ['C:\\fixture\\src\\page-bridge.js', 'C:\\fixture\\src\\page-marker.js', 'C:\\fixture\\src\\probe.js', 'C:\\fixture\\ui\\popup.js']],
  ]) {
    const [bridge, marker, probe, popup] = files.map(file => paths.relative(root, file));
    const matches = pattern => pattern.test('globalThis.chrome') ? [probe, popup] : [bridge, marker];
    assertMarkerFileAllowlist(matches, paths);
    // Extra access must still be rejected on either path implementation.
    assert.throws(() => assertMarkerFileAllowlist(pattern => [...matches(pattern), paths.join('ui', 'extra.js')], paths), assert.AssertionError);
  }
});

// --- A2 静态审计（8 条，按 A5 范围更新了 manifest 与 nativeMessaging 两条）---

test('manifest 是 MV3，只申请固定探针与临时标记权限，不申请持久站点权限', () => {
  const manifest = JSON.parse(read('manifest.json'));
  assert.deepEqual(Object.keys(manifest).sort(), [
    'action',
    'description',
    'key',
    'manifest_version',
    'name',
    'options_ui',
    'permissions',
    'version',
  ]);
  assert.equal(manifest.manifest_version, 3);
  assert.equal(manifest.version, '0.4.2');
  assert.deepEqual(manifest.options_ui, {page: 'settings.html', open_in_tab: true});
  assert.deepEqual(manifest.permissions, ['nativeMessaging', 'activeTab', 'scripting']);
  assert.equal(typeof manifest.key, 'string');
  assert.equal(manifest.action.default_popup, 'popup.html');
  assert.equal(existsSync(path.join(ROOT, manifest.action.default_popup)), true);
  for (const forbidden of [
    'host_permissions',
    'optional_permissions',
    'optional_host_permissions',
    'content_scripts',
    'background',
    'oauth2',
    'externally_connectable',
  ]) {
    assert.equal(Object.hasOwn(manifest, forbidden), false, `manifest 不应含 ${forbidden}`);
  }
  assert.equal(JSON.stringify(manifest).includes('<all_urls>'), false);
});

test('运行时文件没有网络、浏览器历史或任意站点注入；nativeMessaging 只有 probe.js 一处固定调用', () => {
  const text = runtimeText();
  const forbidden = [
    [/\bfetch\s*\(/, 'fetch('],
    [/\bXMLHttpRequest\b/, 'XMLHttpRequest'],
    [/\bWebSocket\b/, 'WebSocket'],
    [/\bEventSource\b/, 'EventSource'],
    [/\bsendBeacon\b/, 'sendBeacon'],
    [/\bconnectNative\b/, 'connectNative'],
    [/\bruntime\s*\.\s*connect\b/, 'runtime.connect'],
    [/navigator\s*\.\s*clipboard/, 'navigator.clipboard'],
    [/\beval\s*\(/, 'eval('],
    [/\bnew\s+Function\b/, 'new Function'],
    [/\bdocument\s*\.\s*write\b/, 'document.write'],
    [/\b(innerHTML|outerHTML|insertAdjacentHTML)\b/, 'HTML 字符串注入'],
    [/\bsetInterval\b/, 'setInterval'],
    [/\brequestAnimationFrame\b/, 'requestAnimationFrame'],
    [/\bchild_process\b/, 'child_process'],
    [/\bexec\s*\(/, 'exec('],
    [/\bspawn\s*\(/, 'spawn('],
    [/javascript:/i, 'javascript: URL'],
  ];

  for (const [pattern, label] of forbidden) {
    assert.equal(pattern.test(text), false, `运行时文件不应出现 ${label}`);
  }

  // 唯一放行的 nativeMessaging：src/probe.js，且只有一个调用点。
  assert.deepEqual(filesMatching(/\bsendNativeMessage\b/), [path.join('src', 'probe.js')]);
  const probe = read(path.join('src', 'probe.js'));
  assert.equal((probe.match(/runtime\.sendNativeMessage\s*\(/g) ?? []).length, 1);
  // Only the fixed literal origin is allowed in runtime source.
  assertMarkerFileAllowlist(filesMatching);
  assert.deepEqual(read(path.join('src', 'page-marker.js')).match(/https?:\/\/[^'"]+/g), ['https://gemini.google.com', 'https://gemini.google.com']);
  assert.deepEqual(read('src/page-bridge.js').match(/https?:\/\/[^'"]+/g), [
    'https://gemini.google.com', 'https://accounts.google.com/ServiceLogin', 'https://accounts.google.com/signin', 'https://gemini.google.com',
  ]);
  assert.equal((read('src/page-bridge.js').match(/browser\.scripting\.executeScript\s*\(/g) ?? []).length, 1);
  // 没有其它 chrome.* API。
  assert.equal(/\bchrome\s*\./.test(text), false, '不应出现其它 chrome.* API');
});

test('只有 probe 超时与用户触发的 bridge 截止/静默计时使用 setTimeout，运行时没有轮询', () => {
  const timeoutUsers = filesMatching(/\bsetTimeout\s*\(/).sort();
  assert.deepEqual(
    timeoutUsers,
    [path.join('src', 'page-bridge.js'), path.join('src', 'probe.js')],
  );
  // probe.js 只允许那个默认的 setTimeout 兜底；超时本身是一次性的，不是轮询。
  assert.equal((read(path.join('src', 'probe.js')).match(/\bsetTimeout\s*\(/g) ?? []).length, 1);

  assert.equal((read('src/page-bridge.js').match(/\bsetTimeout\s*\(/g) ?? []).length, 2);
  const text = runtimeText();
  assert.equal(/\bsetInterval\b/.test(text), false);
  assert.equal(/\brequestAnimationFrame\b/.test(text), false);
});

test('HTML 没有内联脚本或内联事件处理器，且引用的本地资源都存在', () => {
  const htmlFiles = runtimeFiles.filter((file) => file.endsWith('.html'));
  assert.ok(htmlFiles.length >= 3);

  for (const file of htmlFiles) {
    const html = readFileSync(file, 'utf8');
    const relativePath = path.relative(ROOT, file);
    assert.equal(/<script\b(?![^>]*\bsrc\s*=)[^>]*>/i.test(html), false, `${relativePath} 有内联脚本`);
    assert.equal(/\son[a-z]+\s*=/i.test(html), false, `${relativePath} 有内联事件处理器`);

    for (const match of html.matchAll(/(?:href|src)="([^"]+)"/g)) {
      const target = match[1];
      if (/^(?:#|https?:|mailto:|data:)/i.test(target)) continue;
      const localPath = target.split(/[?#]/, 1)[0];
      if (!localPath) continue;
      const resolved = path.resolve(path.dirname(file), localPath);
      assert.equal(
        existsSync(resolved),
        true,
        `${relativePath} 引用的本地资源不存在：${target}`,
      );
    }
  }
});

test('只有 ui-store.js 直接使用 localStorage，且存储只保存白名单字段', () => {
  const users = filesMatching(/\blocalStorage\s*\./);
  assert.deepEqual(users, [path.join('src', 'ui-store.js')]);

  assert.match(read('src/ui-store.js'), /encodeManualMetadata\(records\)/);
  assert.doesNotMatch(read('src/ui-store.js'), /synthetic|writeState/);
});

test('本地合成测试页没有输入控件，也不调用任何写入口', () => {
  const html = readFileSync(new URL('../offline-fixtures/test-page.html', import.meta.url), 'utf8');
  assert.equal(/<\s*(input|textarea|button)\b/i.test(html), false);

  const script = readFileSync(new URL('../offline-fixtures/ui/test-page.js', import.meta.url), 'utf8');
  assert.ok(script.includes('buildTestPageView'), '测试页必须用纯函数选择 worker');
  assert.equal(script.includes("?? 'A'"), false, '测试页不能回退到 Worker A');
  assert.equal(script.includes(": 'A'"), false, '测试页不能回退到 Worker A');
  assert.ok(script.includes('createExpiryTimer'), '测试页必须接入单次到期定时器');
  assert.ok(script.includes('expiryTimer.schedule'), '测试页必须调度到期定时器');
  assert.ok(script.includes('pagehide'), '测试页必须在离开时取消定时器');

  const forbidden = [
    'applyAction',
    'writeState',
    'setItem',
    'removeItem',
    'localStorage.',
    'window.localStorage',
    'show_header',
    'hide_header',
    'verify_link',
    'recheck',
    'unbind',
  ];
  for (const name of forbidden) {
    assert.equal(script.includes(name), false, `测试页脚本不应出现 ${name}`);
  }
});

test('运行时文件与 README 不含本机绝对路径、邮箱或 Windows 用户路径', () => {
  const files = [...runtimeFiles, ...documentationFiles];
  for (const file of files) {
    const text = readFileSync(file, 'utf8');
    const relativePath = path.relative(ROOT, file);
    assert.equal(text.includes(MAC_ABSOLUTE_PREFIX), false, `${relativePath} 含 macOS 绝对路径`);
    assert.equal(text.includes(LINUX_ABSOLUTE_PREFIX), false, `${relativePath} 含 Linux 绝对路径`);
    assert.equal(text.includes(WINDOWS_ABSOLUTE_PREFIX), false, `${relativePath} 含 Windows 用户路径`);
    assert.equal(
      /[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/.test(text),
      false,
      `${relativePath} 含邮箱样式文本`,
    );
  }
});

test('package.json 是纯标准模块，测试只调用 Node 内置 runner', () => {
  const pkg = JSON.parse(readFileSync(new URL('../package.json', import.meta.url), 'utf8'));
  assert.equal(pkg.type, 'module');
  assert.equal(Object.hasOwn(pkg, 'dependencies'), false);
  assert.equal(Object.hasOwn(pkg, 'devDependencies'), false);
  assert.match(pkg.scripts.test, /^node --test /);
  assert.match(pkg.scripts['test:baseline'], /^node --test --test-name-pattern=/);
  assert.match(pkg.scripts.test, /tests\/probe\.test\.js/);
  assert.match(pkg.scripts['test:baseline'], /tests\/probe\.test\.js/);
});

// --- A5 新增静态判据 ---

test('manifest 的固定公开 key 派生稳定扩展 ID，host manifest 模板 allowed_origins 与之一致', () => {
  const manifest = JSON.parse(read('manifest.json'));
  assert.equal(typeof manifest.key, 'string');

  const der = Buffer.from(manifest.key, 'base64');
  assert.ok(der.length > 0);
  assert.equal(der.toString('base64'), manifest.key, 'manifest key 必须是规范 base64');

  const digest = createHash('sha256').update(der).digest('hex');
  const id = [...digest.slice(0, 32)]
    .map((nibble) => String.fromCharCode(97 + parseInt(nibble, 16)))
    .join('');

  assert.equal(id.length, 32);
  assert.equal(id, EXTENSION_ID, '从 manifest key 重算的 ID 必须等于 probe.js 的 EXTENSION_ID');

  const host = JSON.parse(read(path.join('..', 'native-host', 'host-manifest.template.json')));
  assert.deepEqual(host.allowed_origins, [`chrome-extension://${id}/`]);
});

test('host manifest 只是模板：固定 name/origins、安装路径为占位符、绝不注册', () => {
  const file = path.join('..', 'native-host', 'host-manifest.template.json');
  const host = JSON.parse(read(file));

  assert.deepEqual(Object.keys(host).sort(), [
    'allowed_origins',
    'description',
    'name',
    'path',
    'type',
  ]);
  assert.equal(host.name, HOST_NAME);
  assert.equal(host.type, 'stdio');
  assert.deepEqual(host.allowed_origins, [`chrome-extension://${EXTENSION_ID}/`]);

  // path 必须是占位符：既写成占位形态，又确实不存在于磁盘。
  assert.ok(host.path.includes('ABSOLUTE/PATH'), '安装路径必须是占位符');
  assert.equal(existsSync(host.path), false, '模板 path 不能指向真实二进制');

  // 没有任何注册目录字样或安装脚本。
  const allText = [...runtimeFiles, ...documentationFiles]
    .map((f) => readFileSync(f, 'utf8'))
    .join('\n') + read('../native-host/src/main.zig') + read(file);
  assert.equal(/NativeMessagingHosts/i.test(allText), false, '不得出现 host 注册目录');
  assert.equal(/registerNativeMessagingHost/i.test(allText), false, '不得出现注册 API');

  const installers = relative(walk(ROOT)).filter((f) => /\.(sh|ps1|bat|cmd|plist)$/i.test(f));
  assert.deepEqual(installers, [], '本模块不应携带 host/扩展安装脚本');
});

test('A4 host 的固定协议常量与 A5 解析常量一致（防止 schema 漂移）', () => {
  const host = read(path.join('..', 'native-host', 'src', 'main.zig'));

  // host 侧：protocol 1、component 0.1.0、status 固定 not-connected。
  assert.match(host, /pub const protocol_version: u32 = 1;/);
  assert.match(host, /pub const component_version = "0\.1\.0";/);
  assert.match(host, /\\"status\\":\\"not-connected\\"/);

  // 扩展侧：解析器接受的 protocol/status/version 形态必须与 host 一致。
  assert.equal(PROTOCOL_VERSION, 1);
  assert.equal(COMPONENT_VERSION, '0.1.0');
  assert.equal(HOST_STATUS.NOT_CONNECTED, 'not-connected');
  assert.equal(VERSION_PATTERN.test('0.1.0'), true);

  const hostManifest = JSON.parse(read(path.join('..', 'native-host', 'host-manifest.template.json')));
  assert.equal(hostManifest.name, HOST_NAME, 'host manifest name 必须等于 sendNativeMessage 用的固定名字');
});

test('probe.js 只发送两条固定请求，没有接收用户载荷的入口', () => {
  const probe = read(path.join('src', 'probe.js'));
  assert.ok(probe.includes("export const HOST_NAME = 'com.polter.gemini_web.probe'"));
  assert.ok(probe.includes('export const REQUEST_VERSION = Object.freeze({ type: QUERY.VERSION })'));
  assert.ok(probe.includes('export const REQUEST_STATUS = Object.freeze({ type: QUERY.STATUS })'));

  // Chrome 边界只接受白名单里的两条查询，并转发冻结常量，不转发调用方对象。
  assert.match(probe, /export function resolveFixedRequest\(candidate\)/);
  assert.match(probe, /runtime\.sendNativeMessage\(HOST_NAME, canonical,/);
  assert.match(probe, /const canonical = resolveFixedRequest\(candidate\);/);
  assert.match(probe, /TRANSPORT_ERROR\.UNKNOWN_QUERY/);

  // 一次性固定上限与归一化错误码。
  assert.match(probe, /export const PROBE_TIMEOUT_MS = 3000;/);
  assert.match(probe, /TRANSPORT_ERROR\.TIMEOUT/);
  assert.match(probe, /TRANSPORT_ERROR\.NATIVE_HOST/);
  assert.equal(/lastError\.message/.test(probe), false, '不得把原始 lastError 文本带出去');

  // runProbe 只接收 transport，不接收 message/text/payload 之类的入参。
  assert.match(probe, /export async function runProbe\(transport\)/);
  assert.equal(/\bpayload\b/.test(probe), false, '探针模块不应有任意载荷概念');
});

test('控制页只通过点击按钮触发探测：没有自动探测，也仅 popup 有明确发送入口', () => {
  for (const page of ['popup.html', 'settings.html']) {
    const html = read(page);
    assert.match(html, /id="probe-button"/);
    assert.match(html, /探测本地 Native Host（仅手动）/);
    assert.match(html, /src="ui\/diagnostics.js"/);
    if (page === 'popup.html') {
      assert.equal((html.match(/<textarea\b/g) ?? []).length, 1);
      assert.match(html, /<textarea id="bridge-message"/);
      assert.doesNotMatch(html, /<(input|select)\b/i);
    } else assert.doesNotMatch(html, /<(input|textarea|select)\b/i);
  }
  const script = read('ui/diagnostics.js');
  assert.ok(script.includes('bindProbeButton'), '控制页必须通过 bindProbeButton 接线');
  assert.ok(script.includes('createChromeTransport'), '控制页必须使用 Chrome transport');
  assert.ok(script.includes('describeProbeStart'), '点击后必须显示探测中');
  assert.equal(/\brunProbe\s*\(/.test(script), false, 'app.js 不应直接调用 runProbe');
  // 只有点击才会探测：接线函数只在 initProbe 里调用，且没有顶层自动调用。
  assert.equal(script.includes('setInterval'), false);
});

test('formal entries contain no mock or fixture; workspace starts empty', () => {
  const popup = read('popup.html');
  assert.match(popup, /class="button primary" href="workspace.html"/);
  assert.match(popup, /href="settings.html"/);
  assert.doesNotMatch(popup, /popup-status-list/);
  const workspace = read('workspace.html');
  assert.match(workspace, /href="settings.html"/);
  assert.doesNotMatch(runtimeText(), /app\.html|test-page|SYNTHETIC_FIXTURES|polter\.synthetic\.bindings/);
  assert.deepEqual(relative(runtimeFiles.filter(file => file.endsWith('.html'))).sort(), ['diagnostic.html', 'popup.html', 'settings.html', 'workspace.html']);
  assert.doesNotMatch(workspace, /id="probe-button"/);
  const source = read('ui/manual.js');
  assert.match(source, /let records = \[\]/);
  assert.match(source, /暂无实际记录/);
  assert.match(source, /\.textContent = text/);
  assert.match(source, /box\.value = text/);
  assert.match(source, /download\(text, kind === 'result' \? 'manual-receipt\.txt' : 'manual-handoff\.txt', 'text\/plain;charset=utf-8'\)/);
  assert.match(source, /download\(serializeExchange\(value\), 'manual-' \+ kind \+ '\.json', 'application\/json;charset=utf-8'\)/);
  assert.match(source, /new Blob\(\[text\], \{ type \}\)/);
  assert.match(source, /link\.click\(\)/);
  assert.match(source, /writeManualMetadata\(records\)/);
  assert.match(source, /workspaceAnswer\(record,/);
});

test('P3 UI：开发者源工具不是正式随包安装，固定应答不证明身份', () => {
  const app = read('settings.html');
  const preview = read('../ui/index.html');
  assert.match(app, /只表示收到了符合固定协议的应答，不验证 host 发布者或模型身份/);
  assert.match(app, /Gemini \/ Polter CLI 未接入/);
  assert.doesNotMatch(app, /真实本机 host/);
  assert.match(preview, /开发者源工具（P3）/);
  assert.match(preview, /Python 3 和对应 Zig 工具链/);
  assert.match(preview, /当前 App 不随包提供安装器或 host 二进制/);
  assert.match(preview, /P4 独立交付，尚未完成/);
});

test('formal settings has exactly six linked sections and both metadata snapshot entries', () => {
  const settings = read('settings.html');
  const nav = settings.match(/<nav\b[^>]*>([\s\S]*?)<\/nav>/);
  assert.ok(nav, 'settings category navigation must exist');
  const expected = [
    ['general', '常规'], ['web-ai', 'Web AI'], ['cli', 'CLI 支持'],
    ['sessions', '会话管理'], ['diagnostics', '连接诊断'], ['about', '关于'],
  ];
  assert.deepEqual([...nav[1].matchAll(/<a href="#([^"]+)">([^<]+)<\/a>/g)].map(m => m.slice(1)), expected);
  assert.deepEqual([...settings.matchAll(/<section\b[^>]*\bid="([^"]+)"[^>]*>\s*<h2\b[^>]*>([^<]+)<\/h2>/g)].map(m => m.slice(1)), expected);
  assert.match(settings, /数量仅为打开时快照，刷新设置页可重新读取/);
  for (const page of ['popup.html', 'settings.html']) {
    const html = read(page);
    assert.equal((html.match(/id="saved-sessions"/g) ?? []).length, 1);
    assert.equal((html.match(/src="ui\/settings\.js"/g) ?? []).length, 1);
  }
});
