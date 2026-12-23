// Run with a staged OpenSkydive runtime and Chrome for Testing. The only
// page is local, in a fresh profile with no extensions or user cookies.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as delay } from 'node:timers/promises';
import { pathToFileURL } from 'node:url';

const root = resolve(process.argv[2]);
const native = process.argv.includes('--native-windows');
if (native) assert.equal(process.platform, 'win32');
const app = native ? 'chrome.exe' : 'Chromium';
const sdk = name => import(pathToFileURL(join(root, 'node_modules/@modelcontextprotocol/sdk/dist/esm/client', name + '.js')));
const { Client } = await sdk('index');
const { StdioClientTransport } = await sdk('stdio');
const node = process.platform === 'win32' ? join(root,'node.exe') : resolve(root,'../../Helpers/openskydive-node');
const dir = await mkdtemp(join(tmpdir(), 'OpenSkydive test '));
const config = join(dir, '浏览器 授权.json');
let ready = false, clicks = 0;
const server = createServer((req, res) => {
  if (req.url === '/clicked') clicks++;
  if (req.url === '/ready') ready = true;
  res.writeHead(200, {'Content-Type':'text/html; charset=utf-8'});
  res.end(req.url === '/' ? '<title>OSDNativeTest</title><button onclick="fetch(\'/clicked\')">查看测试客户</button><script>fetch("/ready")</script>' : '');
});
server.listen(0, '127.0.0.1');
await once(server, 'listening');
const chrome = spawn(process.argv[3], [
  ...(native ? [] : ['--headless=new','--remote-debugging-port=0']),
  '--disable-extensions','--no-first-run','--no-default-browser-check','--disable-sync',
  '--user-data-dir='+dir,'http://127.0.0.1:'+server.address().port+'/'], {stdio:'ignore'});
const client = new Client({name:'fixture',version:'1'});
try {
  for (let i=0; !ready && i<150; i++) await delay(100);
  assert(ready, 'Chrome did not load the fixture');
  const port = native ? null : (await readFile(join(dir, 'DevToolsActivePort'), 'utf8')).split('\n')[0].trim();
  const transport = new StdioClientTransport({
    command:node, args:['--no-addons',join(root,'morning-mist.mjs'),'--browser-config',config],
    env:{...process.env, OPENSKYDIVE_BROWSER_CDP:port ? 'chromium='+port : ''},
  });
  await client.connect(transport);
  if (native) {
    const observation = await client.callTool({name:'observe', arguments:{app}});
    assert.match(observation.content[0].text, /button 查看测试客户/);
  }
  const click = () => client.callTool({name:'act',arguments:{app,steps:[{click:'查看测试客户'}],state:'none'}});
  assert.equal((await click()).isError, true);
  assert.equal(clicks,0);
  await writeFile(config, JSON.stringify({mcpBrowserControl:true,browserControlOff:native ? ['edge'] : ['chrome','edge']}));
  const answer = await click();
  assert(!answer.isError, answer.content[0].text.slice(0,300));
  for (let i=0; !clicks && i<50; i++) await delay(50);
  assert.equal(clicks,1);
  // Revoke the target but leave another browser enabled.
  await writeFile(config, JSON.stringify({mcpBrowserControl:true,browserControlOff:['chrome','chromium']}));
  assert.equal((await click()).isError,true);
  await delay(150);
  assert.equal(clicks,1);
  console.log('PASS: OpenSkydive MCP denied by default, clicked once after grant, stopped on revocation');
} finally {
  await client.close();
  if (chrome.exitCode === null && chrome.signalCode === null) {
    const exit = once(chrome,'exit');
    chrome.kill();
    await exit;
  }
  server.closeAllConnections();
  server.close();
  await rm(dir,{recursive:true,force:true,maxRetries:3});
}
