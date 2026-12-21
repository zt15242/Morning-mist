// Private JSON lines on the HUD's stdin/stdout. No listener, CLI secrets,
// shared server, upstream account or automatic fallback to a hosted model.
import { createInterface } from 'node:readline';
import { randomUUID } from 'node:crypto';
import { AgentRun } from './src/agent/loop.js';
import { ChatBrain } from './src/agent/chat.js';
import { RealtimeBrain } from './src/agent/realtime.js';
import { Thread } from './src/agent/thread.js';
import { Vision } from './src/vision/index.js';

const tools = new Set(['observe','click','type_text','press_key','scroll','wait_for',
  'open_app','activate_app','draw','quit_app']);
export function runHud(runtime, send = event => process.stdout.write(JSON.stringify(event) + '\n')) {
  let active, thread = new Thread();
  const pending = new Map();
  function gate(name, args, signal) {
    if (!tools.has(name)) return 'This action is not available in Morning Mist.';
    if (signal.aborted) return 'Cancelled';
    return new Promise(resolve => {
      const id = randomUUID();
      const cancel = () => answer(false);
      const answer = allowed => {
        signal.removeEventListener('abort', cancel);
        pending.delete(id);
        resolve(allowed ? null : 'The user denied this action. Do not retry it.');
      };
      signal.addEventListener('abort', cancel, {once:true});
      pending.set(id, answer);
      send({type:'approval', id, name, args});
    });
  }
  function handle(msg) {
    if (msg.type === 'approve') return pending.get(msg.id)?.(msg.allow === true);
    if (msg.type === 'stop') return active?.stop();
    if (msg.type === 'steer') return active?.steer(msg.text);
    if (active || msg.type !== 'start') return;
    if (msg.fresh) thread = new Thread({observations:String(msg.memory ?? "").slice(0,4000)});
    const cfg = msg.config;
    const brain = cfg.live ? new RealtimeBrain(cfg) : new ChatBrain(cfg);
    if (!cfg.live) runtime.engine.vision = new Vision(cfg);
    const redact = s => String(s).replaceAll(cfg.apiKey, '[redacted]').slice(0, 16000);
    const run = new AgentRun({
      id:randomUUID(), instruction:msg.text, rt:runtime, brain, thread,
      gate, only:tools, canDraw:true, agent:'Morning Mist',
      emit(event) {
        if (event.type === 'text') send({type:'text', delta: event.delta});
        if (event.type === 'tool') send({type:'tool', name:event.name, state:event.state});
      },
    });
    active = run;
    run.start().then(result => {
      active = null;
      send({type:'final', ok:result.ok, state:result.state, text:redact(result.text)});
    }).catch(() => {
      active = null;
      send({type:'final', ok:false, state:'error', text:'OpenSkydive planner failed.'});
    });
  }
  const reader = createInterface({input:process.stdin, crlfDelay:Infinity});
  reader.on('line', line => {
    try { handle(JSON.parse(line)); }
    catch { send({type:'final', ok:false, state:'error', text:'Invalid planner configuration.'}); }
  });
  reader.once('close', () => active?.stop());
}
