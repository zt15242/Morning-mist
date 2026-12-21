// Private stdio endpoint. Never forward to an installed OpenSkydive HTTP
// service or read another app’s credentials.
import { spawn } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { once } from 'node:events';
import { mkdtempSync, rmSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { StdioServerTransport } from '@modelcontextprotocol/sdk/server/stdio.js';
import { CallToolRequestSchema } from '@modelcontextprotocol/sdk/types.js';
import { Vision } from './src/vision/index.js';
import { ACTIONS, DOMAINS } from './src/discovery/catalog.js';
import { windowsNames } from './windows-apps.mjs';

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
const dir = win ? null : mkdtempSync('/tmp/mm-osd-');
const socket = win ? '\\\\.\\pipe\\mm-osd-' + randomUUID() : join(dir, 'native.sock');
let child;
async function launchHelper(exe) {
  const env = { ...process.env, OPENSKYDIVE_NATIVE_SOCK: socket };
  if (dir) env.OPENSKYDIVE_NATIVE_LOCK = join(dir, 'native.lock');
  child = spawn(exe, [], { env, stdio: 'ignore', windowsHide: true });
  await once(child, 'spawn');
}
process.once('exit', () => {
  if (child && child.exitCode === null) child.kill();
  if (dir) rmSync(dir, { recursive: true, force: true });
});
const executor = new NativeExecutor({ nativeApp, socket }, () => {}, {
  launchHelper, names: win ? windowsNames : undefined,
});
const { MM_OSD_BASE: base, MM_OSD_MODEL: model, MM_OSD_TOKEN: apiKey } = process.env;
for (const key of ['MM_OSD_BASE', 'MM_OSD_MODEL', 'MM_OSD_TOKEN']) delete process.env[key];
const configured = base && /^http:\/\/127\.0\.0\.1:\d+\/p\/[^/]+$/.test(base) && model && apiKey;
function unavailable() { throw new Error('No Morning Mist vision model. Use observe with screenshot:true, then act by index or [x,y].'); }
const runtime = new Runtime({}, {
  executor, desk: 'all', log: () => {},
  vision: configured
    ? new Vision({name:'Morning Mist', format:'anthropic', model, baseUrl:base + '/v1', apiKey})
    : { locate:unavailable, locateMany:unavailable, check:unavailable },
});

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
