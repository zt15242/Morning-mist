// Private stdio endpoint. Never forward to an installed OpenSkydive HTTP
// service or read another app’s credentials.
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { isAbsolute, join, resolve } from 'node:path';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { Vision } from './src/vision/index.js';
import { ACTIONS, DOMAINS } from './src/discovery/catalog.js';
import { waitForWebContent, windowsNames } from './windows-apps.mjs';
import { guardInputs } from './src/executor/guard.js';
import { webRoute } from './src/executor/web-route.js';
import { browserAllowed, browserOf } from './src/executor/browsers.js';
import { knownHighRisk } from './src/executor/highrisk.js';
import { activePort, envPorts } from './src/web-core/web-cdp.js';
import { isCaptureToken } from './src/capture-token.js';
import { mcpBrowserAllowed } from './src/executor/mcp-browser.js';
import { ConsentGate, consentInputs } from './src/consent/index.js';

// Only Morning Mist's Settings page grants browser input. Never inherit
// the standalone OpenSkydive app's config or its connected-agent grant.
const config = process.argv[2] === '--browser-config' ? process.argv.splice(2, 2)[1] : null;
if (config && !isAbsolute(config)) throw new Error('Expected an absolute browser config path');
process.env.OPENSKYDIVE_CONFIG = config ?? join(import.meta.dirname, 'no-browser-grant.json');

// Remove provider management before discovery builds its lookup tables.
for (const entries of [ACTIONS, DOMAINS]) {
  for (let i = entries.length - 1; i >= 0; i--) {
    if (entries[i].app === 'providers') entries.splice(i, 1);
  }
}
const { Runtime, TOOLS } = await import('./src/tools.js');
const { NativeExecutor } = await import('./src/executor/native.js');

const win = process.platform === 'win32';
const nativeApp = win
  ? join(import.meta.dirname, 'openskydive-native.exe')
  : resolve(import.meta.dirname, '../../Helpers/OpenSkydiveNative.app/Contents/MacOS/OSDNative');
// A private socket and lock per session keep element IDs and helper
// lifetimes separate. The upstream desk lock still orders desktop actions.
const dir = mkdtempSync(win ? join(tmpdir(), 'mm-osd-') : '/tmp/mm-osd-');
const socket = win ? '\\\\.\\pipe\\mm-osd-' + randomUUID() : join(dir, 'native.sock');
// Never inherit another OpenSkydive instance's high-risk application grants.
process.env.OPENSKYDIVE_HIGHRISK_GRANTS = join(dir, 'high-risk-grants.json');
let child;
async function launchHelper(exe) {
  const env = { ...process.env, OPENSKYDIVE_NATIVE_SOCK: socket };
  if (!win) env.OPENSKYDIVE_NATIVE_LOCK = join(dir, 'native.lock');
  child = spawn(exe, [], { env, stdio: 'ignore', windowsHide: true });
  await once(child, 'spawn');
}
process.once('exit', () => {
  if (child && child.exitCode === null) child.kill();
  rmSync(dir, { recursive: true, force: true });
});
const native = new NativeExecutor({ nativeApp, socket }, () => {}, {
  launchHelper, names: win ? windowsNames : undefined,
});
if (win) waitForWebContent(native);
// Same order as OpenSkydive's native/backend.js. Keep our per-session
// helper and apply the user's browser choices to every input, including
// native planner calls and application names resolved by the OS.
// Morning Mist has no UI for the standalone consent flow. Protected actions
// stay blocked, rather than inheriting permission or waiting on another app.
const consent = new ConsentGate({ appWaitMs: 0 });
const executor = guardInputs(consentInputs(webRoute(native), consent), {
  allowed: hit => !!config && browserAllowed(hit) && mcpBrowserAllowed(),
  granted: () => false,
  notice: false,
});
const { MM_OSD_BASE: base, MM_OSD_MODEL: model, MM_OSD_TOKEN: apiKey } = process.env;
for (const key of ['MM_OSD_BASE', 'MM_OSD_MODEL', 'MM_OSD_TOKEN']) delete process.env[key];
const configured = base && /^http:\/\/127\.0\.0\.1:\d+\/p\/[^/]+$/.test(base) && model && apiKey;
function unavailable() { throw new Error('No Morning Mist vision model. Use observe with screenshot:true, then act by index or [x,y].'); }
const runtime = new Runtime({}, {
  executor, consent, desk: 'all', log: () => {},
  vision: configured
    ? new Vision({name:'Morning Mist', format:'anthropic', model, baseUrl:base + '/v1', apiKey})
    : { locate:unavailable, locateMany:unavailable, check:unavailable },
});

// Upstream Engine resolves string targets to accessibility indices before
// click(), skipping webRoute.clickText. Keep index/coordinate/token handling
// intact and only route plain labels when OpenSkydive sees a web endpoint.
const nativeStep = runtime.engine.act.bind(runtime.engine);
runtime.engine.act = async (app, step, located, hooks = {}) => {
  if ('fill_password' in step) throw new Error('Enter passwords manually in Morning Mist.');
  if (typeof step.click === 'string' && step.click.trim() &&
      !isCaptureToken(step.click) && !hooks.captureId && Object.keys(step).length === 1) {
    const browser = browserOf(knownHighRisk(app));
    if (browser && (envPorts().has(browser.id) || activePort(browser.id))) {
      await hooks.onStep?.({ app, action:'click', point:null, size:null, label:step.click });
      hooks.signal?.throwIfAborted();
      return executor.clickText(app, step.click);
    }
  }
  return nativeStep(app, step, located, hooks);
};

// Keep the complete instructions inside the host's tool description limit.
const observe = TOOLS.find(t => t.name === 'observe');
const act = TOOLS.find(t => t.name === 'act');
observe.description = 'Inspect an application with OpenSkydive. Returns its accessibility tree, element indices for act, and optional screenshot or OCR text. Set screenshot:true to work by coordinates. May reopen a hidden window.';
if (win) {
  observe.description += ' On Windows, observe also launches installed apps. Use an executable name, Start menu name or AppUserModelID. For Paint (画图) use app:"mspaint". list_apps only lists specialized actions, so an app can be opened even if absent there.';
  for (const tool of [observe, act]) {
    tool.inputSchema.properties.app.description = 'Windows application name, executable or AppUserModelID. Use the same value for observe and act.';
  }
}
act.description = 'Control one app with OpenSkydive, in the background where supported. Drawing, WeChat input and some Windows actions may take focus. First observe the app. Pass capture_id for indexed actions. Supply an ordered steps array of {click:index|[x,y],option?,modifiers?,hold_ms?}, {type:text}, {key:xdotool_key}, {scroll:{target,direction,pages}}, {drag:{from:[x,y],to:[x,y]}}, {strokes:polylines}, {draw:polylines}, {shift:{target,by,px_per_unit}}, {quit:true} or {wait:condition,timeout_ms?}. Waits run locally. Check the returned effect and observe again when uncertain. For app-specific actions use search_actions, get_action_guide and execute_action.';
act.description += ' For browsers, check the target page first. Prefer {click:"exact visible text"} for OpenSkydive web input. Access is managed in Morning Mist Settings → Browser → OpenSkydive. Never retry a submission without verifying the result.';
if (configured) {
  act.description += ' Use {locate_click:description} for visual targeting or {wait:{vision:question}} and until.vision for visual checks. static_layout:true batches visual targets on a fixed screen.';
} else {
  const fields = act.inputSchema.properties;
  delete fields.static_layout;
  delete fields.until.properties.vision;
  fields.until.description = 'One of {ax_contains:text}, {ax_absent:text}, {screen_changed:true}';
}

async function stop() {
  await executor.close();
  process.exit(0);
}
process.stdin.once('end', stop);
process.once('SIGTERM', stop);
process.once('SIGINT', stop);
if (process.argv[2] === '--check-native') {
  const health = await executor.op('health');
  if (!child || health.pid !== child.pid) throw new Error('Unexpected OpenSkydive helper');
  console.log(JSON.stringify(health));
  await stop();
} else if (process.argv[2] === '--http') {
  const {serve} = await import('./local-mcp.mjs');
  await serve(runtime);
} else if (process.argv[2] === '--hud') {
  const {runHud} = await import('./hud-agent.mjs');
  runHud(runtime);
} else {
  const server = runtime.server('morning-mist');
  server.setRequestHandler(CallToolRequestSchema, ({params},{signal}) =>
    runtime.call(params.name, params.arguments ?? {}, 'morning-mist', {queued:signal,signal}));
  await server.connect(new StdioServerTransport());
}
