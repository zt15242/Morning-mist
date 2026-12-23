// Run against a staged bundle. All model responses are local fixtures;
// the only proposed native operation is rejected before execution.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {createServer} from 'node:http';
import {once} from 'node:events';
import {createInterface} from 'node:readline';
import {resolve} from 'node:path';
import {pathToFileURL} from 'node:url';
const root = resolve(process.argv[2]);
const node = process.platform === 'win32' ? resolve(root,'node.exe') : resolve(root,'../../Helpers/openskydive-node');
const script = resolve(root,'morning-mist.mjs');
const { windowsNames, waitForWebContent } = await import(pathToFileURL(resolve(root,'windows-apps.mjs')));
assert.equal(windowsNames.resolve('Google Chrome'), 'chrome.exe');
assert.equal(windowsNames.resolve('Microsoft Edge'), 'msedge.exe');
let reads = 0;
const fixture = {ax:async () => ++reads === 1 ? '12 tab item Test' : '14 document Customer'};
waitForWebContent(fixture, async () => {});
assert.equal(await fixture.ax('Chrome'), '14 document Customer');
assert.equal(reads, 2);
for (const name of ['画图工具', '画图', 'Paint', 'Microsoft Paint']) {
  assert.equal(windowsNames.resolve(name), 'mspaint');
}
assert.equal(windowsNames.resolve('记事本'), 'notepad');
for (const name of ['画图 3D', 'Microsoft.Paint_8wekyb3d8bbwe!App', 'C:\\Program Files\\Paint.exe']) {
  assert.equal(windowsNames.resolve(name), name);
}
let answer, seen;
const server = createServer(async (req,res)=>{
  let text='';
  for await(const chunk of req) text+=chunk;
  seen = JSON.parse(text);
  assert.equal(req.url,'/p/test/v1/messages');
  assert.equal(req.headers['x-api-key'],'fixture');
  assert.equal(seen.model,'vision-fixture');
  if(answer === 'hold') return;
  res.writeHead(200,{'content-type':'text/event-stream'});
  const emit = (type,data={})=>res.write('event: '+type+'\ndata: '+JSON.stringify({type,...data})+'\n\n');
  emit('message_start',{message:{model:'vision-fixture',id:'test'}});
  const tool = answer === 'ask';
  emit('content_block_start',{index:0,content_block:tool?{type:'tool_use',name:'observe',id:'call1'}:{type:'text',text:''}});
  emit('content_block_delta',{index:0,delta:tool?{type:'input_json_delta',partial_json:'{"app":"TestFixture"}'}:{type:'text_delta',text:answer}});
  emit('content_block_stop',{index:0});
  emit('message_delta',{delta:{stop_reason:tool?'tool_use':'end_turn'}});
  emit('message_stop');
  res.end();
});
server.listen(0,'127.0.0.1');
await once(server,'listening');
const base='http://127.0.0.1:'+server.address().port+'/p/test';
const config = {name:'Morning Mist',format:'anthropic',baseUrl:base+'/v1',model:'vision-fixture',apiKey:'fixture'};
const child = spawn(node,['--no-addons',script,'--hud'],{stdio:['pipe','pipe','inherit']});
const messages = createInterface({input:child.stdout})[Symbol.asyncIterator]();
const send = msg=>child.stdin.write(JSON.stringify(msg)+'\n');
const until = async type=>{
  while (true) {
    const {done,value}=await messages.next();
    assert(!done,'helper closed');
    const event=JSON.parse(value);
    if(event.type===type) return event;
    if(event.type==='final') throw new Error(event.text);
  }
};
const timer = setTimeout(()=>{child.kill();server.closeAllConnections();throw new Error('timed out');},15000);
try {
  answer='ask';
  send({type:'start',fresh:true,config,text:'inspect TestFixture',memory:'fixture preference'});
  const request = await until('approval');
  assert.equal(request.name,'observe');
  assert.match(JSON.stringify(seen),/fixture preference/);
  answer='declined';
  send({type:'approve',id:request.id,allow:false});
  assert.equal((await until('final')).text,'declined');
  assert.match(JSON.stringify(seen),/denied/);
  answer='ask';
  send({type:'start',config,text:'check again'});
  await until('approval');
  answer='corrected';
  send({type:'steer',text:'change course'});
  assert.equal((await until('final')).text,'corrected');
  assert.match(JSON.stringify(seen),/change course/);
  answer='ask';
  send({type:'start',config,text:'inspect'});
  await until('approval');
  send({type:'stop'});
  assert.equal((await until('final')).state,'stopped');
  const {Vision}=await import(pathToFileURL(resolve(root,'src/vision/index.js')));
  const vision = new Vision(config);
  const png = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=','base64');
  answer='{"x":0,"y":0}';
  assert.deepEqual((await vision.locate(png,'dot')).point,[0,0]);
  answer='yes';
  assert((await vision.check(png,'visible?')).yes);
  console.log('PASS: planner, local preferences, approval denial, steering, stop, visual targeting and checks');
} finally {
  clearTimeout(timer);
  child.stdin.end();
  server.closeAllConnections();
  server.close();
}

const service = spawn(node,['--no-addons',script,'--http'],{stdio:['pipe','pipe','inherit']});
const lines = createInterface({input:service.stdout})[Symbol.asyncIterator]();
const read = async()=>JSON.parse((await lines.next()).value);
const limit = setTimeout(()=>{service.kill();throw new Error('bridge timeout');},10000);
try {
  const {url,token}=await read();
  assert.equal(new URL(url).hostname,'127.0.0.1');
  const post=(method,params={},key=token)=>fetch(url,{method:'POST',headers:{
    'content-type':'application/json','accept':'application/json, text/event-stream',
    authorization:'Bearer '+key},body:JSON.stringify({jsonrpc:'2.0',id:1,method,params})});
  assert.equal((await post('tools/list',{},'wrong')).status,403);
  const list = await (await post('tools/list')).json();
  assert.deepEqual(list.result.tools.map(t=>t.name),['observe','act','list_apps','search_actions','get_action_guide','execute_action']);
  const call = post('tools/call',{name:'observe',arguments:{app:'TestFixture'}});
  const request = await read();
  assert.equal(request.type,'approval');
  service.stdin.write(JSON.stringify({type:'approve',id:request.id,allow:false})+'\n');
  const reply=await (await call).json();
  assert.equal(reply.result.isError,true);
  assert.match(reply.result.content[0].text,/No desktop approval/);
  console.log('PASS: local MCP tools, authentication and approval denial');
} finally {
  clearTimeout(limit);
  service.stdin.end();
}
