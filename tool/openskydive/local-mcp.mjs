// Opt-in MCP over loopback. A fresh token and port for every start; a
// caller still needs the user to approve each desktop operation in the HUD.
import { createServer } from 'node:http';
import { randomBytes, randomUUID, timingSafeEqual } from 'node:crypto';
import { createInterface } from 'node:readline';
import { StreamableHTTPServerTransport } from '@modelcontextprotocol/sdk/server/streamableHttp.js';
import { CallToolRequestSchema } from '@modelcontextprotocol/sdk/types.js';

export async function serve(runtime) {
  const token = randomBytes(32).toString('hex');
  const auth = Buffer.from('Bearer ' + token);
  const emit = e => process.stdout.write(JSON.stringify(e)+'\n');
  let pending;
  const reader = createInterface({ input:process.stdin, crlfDelay:Infinity });
  reader.on('line', line => {
    let cmd;
    try { cmd = JSON.parse(line); } catch { return; }
    if (pending && cmd.type === 'approve' && cmd.id === pending.id) pending.finish(cmd.allow === true);
  });
  function ask(name,args,signal) {
    if (pending || signal.aborted) return false;
    return new Promise(resolve=>{
      const id=randomUUID();
      const cancel=()=>finish(false);
      const timeout=setTimeout(cancel,60000);
      function finish(allowed) {
        clearTimeout(timeout);
        signal.removeEventListener('abort',cancel);
        pending=null;
        emit({type:'resolved',id});
        resolve(allowed);
      }
      pending={id,finish};
      signal.addEventListener('abort',cancel,{once:true});
      emit({type:'approval',id,name:'MCP · '+name,args});
    });
  }
  const http = createServer(async (req,res)=>{
    const given = Buffer.from(req.headers.authorization ?? '');
    if (req.headers.host !== '127.0.0.1:'+http.address().port || req.headers.origin ||
        given.length !== auth.length || !timingSafeEqual(given,auth)) return res.writeHead(403).end();
    if (req.url !== '/mcp' || req.method !== 'POST') return res.writeHead(404).end();
    const server = runtime.server('local-mcp');
    const transport = new StreamableHTTPServerTransport({sessionIdGenerator:undefined,enableJsonResponse:true});
    const controller = new AbortController();
    res.once('close',()=>{controller.abort();void server.close();});
    server.setRequestHandler(CallToolRequestSchema, async ({params})=>{
      const {name,arguments:args={}} = params;
      const signal=controller.signal;
      if (!['list_apps','search_actions','get_action_guide'].includes(name) &&
          !await ask(name,args,signal)) {
        return {isError:true,content:[{type:'text',text:'No desktop approval.'}]};
      }
      return runtime.call(name,args,'local-mcp',{queued:signal,signal});
    });
    try {
      const chunks=[];
      let length=0;
      for await(const chunk of req) {
        length+=chunk.length;
        if (length>1024*1024) return res.writeHead(413).end();
        chunks.push(chunk);
      }
      const body=JSON.parse(Buffer.concat(chunks).toString());
      await server.connect(transport);
      await transport.handleRequest(req,res,body);
    } catch {
      if (!res.headersSent) res.writeHead(400);
      res.end();
    }
  });
  http.listen(0,'127.0.0.1',()=>emit({type:'ready',url:'http://127.0.0.1:'+http.address().port+'/mcp',token}));
  reader.once('close',()=>{pending?.finish(false);http.close();http.closeAllConnections();});
}
