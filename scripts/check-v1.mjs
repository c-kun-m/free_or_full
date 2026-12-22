// Run "pnpm build" and build backend/cmd/assistant into .local/assistant first.
// Both hosts use temporary DBs and deterministic providers. No account is used.
import assert from 'node:assert/strict';
import { execFile, spawn } from 'node:child_process';
import { promisify } from 'node:util';
import { once } from 'node:events';
import { mkdtemp, readFile, rm, mkdir, writeFile } from 'node:fs/promises';
import https from 'node:https';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { createHash, X509Certificate, randomUUID } from 'node:crypto';
import { setTimeout as delay } from 'node:timers/promises';
import WebSocket from 'ws';
import selfsigned from 'selfsigned';
import { createApp } from '../dist/apps/companion/src/server.js';
import { desktopPair, pairedBenchmark, recordPersistence } from './bench-v1.mjs';

const cases = JSON.parse(await readFile(new URL('../packages/contracts/v1/cases.json', import.meta.url)));
const exe = resolve(process.env.PA_DEMO_EXE ?? (process.platform === 'win32' ? '.local/assistant.exe' : '.local/assistant'));
const deadline = (event, ms = 8000) => new Promise((accept, reject) => {
  const timer = setTimeout(() => reject(Error('Timeout during v1 validation')), ms);
  event.then(accept, reject).finally(() => clearTimeout(timer));
});

async function legacy(dir, comparison) {
  let decide;
  const engine = {
    async run(input, hooks) {
      await hooks.started('demo-' + randomUUID(), randomUUID());
      if (input.prompt === 'hold') {
        if (!input.signal.aborted) await once(input.signal, 'abort');
        return 'cancelled';
      }
      if (input.prompt === 'approval') {
        const answered = new Promise(r => { decide = r; });
        await hooks.approval({ id: randomUUID(), expires_at: new Date(Date.now()+60000).toISOString(),
          method: 'item/commandExecution/requestApproval', description: '模拟审批，不执行命令' });
        const allow = await answered;
        await hooks.approval(null);
        if (!allow) { await hooks.text('模拟任务：已拒绝'); return 'succeeded'; }
      }
      await hooks.text('模拟任务：已完成');
      return 'succeeded';
    },
    decide(_, allow) { decide(allow); },
    async close() { decide?.(false); }
  };
  const tls = await selfsigned.generate([{ name: 'commonName', value: 'localhost' }], {
    keySize: 2048, algorithm: 'sha256',
    extensions: [{ name:'subjectAltName', altNames:[{ type:7, ip:'127.0.0.1' }] }]
  });
  const service = await createApp({ dbPath: join(dir, 'legacy.sqlite'), projectName: 'demo', engine,
    tls: { cert: tls.cert, key: tls.private },
    assistantFactory: () => ({
      async run({ turn, text, signal }) {
        await text('模拟回复：');
        if (turn.prompt === 'hold') { if (!signal.aborted) await once(signal, 'abort'); return; }
        await delay(40);
        await text(turn.prompt + ' ');
      }
    })
  });
  try {
    const persistence = comparison ? await service.store.call('persistence',
      {requireFull: comparison==='full-diagnostic'}) : null;
    const url = await service.app.listen({ host: '127.0.0.1', port: 0 });
    return { url, ca: tls.cert, code: service.pairingCode, persistence, stop: () => service.app.close() };
  } catch(error) { await service.app.close(); throw error; }
}

async function native(dir, live = false, binary = exe) {
  const deep = live === 'deepseek' || live === 'controlled';
  const mode = deep ? ['--deepseek', 'deepseek-flash'] : live ? ['--ollama-local', 'pa-fixture:1'] : ['--demo'];
  if (live === 'controlled') {
    const library=join(dir,'public-reference');
    await mkdir(library);
    await writeFile(join(library,'beans.md'),'咖啡产地与品种记录。供分析的本地资料。');
    mode.push('--deepseek-daily-fen','500','--deepseek-monthly-fen','2500','--research-dir',library);
  }
  const env = Object.fromEntries(Object.entries(process.env).filter(([key]) =>
    !/^(DEEPSEEK_API_KEY|ds-apikey|OPENAI_API_KEY|GEMINI_API_KEY|GOOGLE_API_KEY)$/i.test(key)));
  if (deep) env['ds-apikey'] = 'offline-fixture-only';
  const child = spawn(binary, [...mode,'--listen','127.0.0.1:0','--data',dir],
    { windowsHide: true, env, stdio: ['ignore','pipe','inherit'] });
  const closed = once(child, 'close');
  const stop = async () => { child.kill(); await closed; };
  try {
    const banner = await deadline(new Promise((accept,reject) => {
      let text = '';
      child.stdout.on('data', chunk => {
        text += chunk;
        if (/Address: https:.*\n/.test(text)) accept(text);
      });
      closed.then(() => reject(Error('Go service exited before binding')), reject);
    }));
    const cert = new X509Certificate(await readFile(join(dir,live ? 'live-identity.pem' : 'demo-identity.pem')));
    assert.equal(cert.fingerprint256.replaceAll(':','').toLowerCase(), banner.match(/SHA-256: (\w+)/)[1]);
    const mode = banner.match(/SQLite: journal=(\w+) synchronous=(\d+)/);
    const persistence=mode?{journal:mode[1],initial:Number(mode[2]),synchronous:Number(mode[2])}:null;
    return { url: banner.match(/Address: (https:\/\/\S+)/)[1], code: banner.match(/minutes\): (\w+)/)[1], ca: cert.toString(), persistence, stop };
  } catch (error) { await stop(); throw error; }
}

async function withHost(start, fn) {
  const dir = await mkdtemp(join(tmpdir(),'pa-v1-'));
  const connections = [];
  const agent = new https.Agent({ keepAlive: true });
  let host;
  try {
    host = await start(dir);
    const headers = {};
    const request = (path, body, expected = 200, extra = {}, method = body ? 'POST' : 'GET') => deadline(new Promise((accept, reject) => {
      const req = https.request(host.url+path,{ agent, ca:host.ca, method,
        headers: { ...headers, ...extra, ...(body ? { 'content-type': 'application/json' } : {}) } }, res => {
        let text = '';
        res.setEncoding('utf8');
        res.on('data',chunk => { text+=chunk; });
        res.on('end',() => {
          try {
            assert.equal(res.statusCode, expected, path+' returned '+res.statusCode+' (expected '+expected+')');
            accept(JSON.parse(text));
          } catch (err) {reject(err);}
        });
      });
      req.on('error',reject);
      req.end(body ? JSON.stringify(body) : undefined);
    }));
    const open = (after, onEvent) => {
      const ws = new WebSocket(host.url.replace('https:', 'wss:')+'/v1/events?after='+after,{ca:host.ca, headers});
      ws.on('message', raw => onEvent(JSON.parse(raw.toString())));
      connections.push(ws);
      return deadline(once(ws,'open'));
    };
    assert.equal((await request('/health')).protocol_version,1);
    await request('/v1/snapshot',null,401);
    await request('/health',null,403,{origin:'https://untrusted.example'});
    const claim = { ...cases.pair, code:host.code };
    const { token, device_id } = await request('/v1/pairings/claim',claim,201);
    headers.authorization = 'Bearer '+token;
    await request('/v1/pairings/claim',claim,401);
    return await fn(request, open, device_id, host.persistence);
  } finally {
    for (const ws of connections) ws.terminate();
    agent.destroy();
    await host?.stop();
    await rm(dir,{recursive:true,force:true,maxRetries:4});
  }
}

function checkKeys(record, keys) {
  for (const name of keys) assert.ok(Object.hasOwn(record,name),'missing '+name);
}
async function verify(request,open,device) {
  const waitFor = async (path,status) => {
    for (let i=0;i<100;i++){
      const value=await request(path);
      if (value.status===status) return value;
      await delay(20);
    }
    throw Error('Expected '+status);
  };
  const info = await request('/v1/info');
  assert.equal(info.assistant.configured,true);
  assert.deepEqual(await request('/v1/snapshot'),{tasks:[],chats:[],cursor:0});
  const chat = '/v1/chats';
  const task = '/v1/tasks';
  const [a,b] = await Promise.all([1,2].map(()=>request(chat,cases.message,202)));
  assert.equal(a.id,b.id);
  assert.equal(a.device_id,device);
  checkKeys(a,cases.chatKeys);
  await request(chat,{...cases.message,prompt:'changed'},cases.conflict);
  await request(chat,{...cases.message,request_id:'not-valid!'},400);
  const answer=await waitFor(chat+'/'+a.id,'succeeded');
  assert.equal(answer.output.trim(),'模拟回复：'+cases.message.prompt);
  const hold=await request(chat,{...cases.cancel,conversation_id:a.conversation_id},202);
  assert.equal(hold.conversation_id,a.conversation_id);
  assert.equal((await request(chat+'/'+hold.id+'/cancel',{})).status,'cancelled');
  const pending=await request(task,cases.stopTask,202);
  checkKeys(pending,cases.taskKeys);
  await waitFor(task+'/'+pending.id,'running');
  await request(task+'/'+pending.id+'/cancel',{});
  await waitFor(task+'/'+pending.id,'cancelled');
  for(const [input,allow] of [[cases.code,true],[cases.rejected,false]]){
    const item=await request(task,input,202);
    const path=task+'/'+item.id;
    const ready=await waitFor(path,'waiting_approval');
    checkKeys(ready.approval,['id','method','description','expires_at']);
    await request(path+'/approval',{approval_id:'wrong',allow},409);
    const approval={approval_id:ready.approval.id,allow};
    assert.equal((await request(path+'/approval',approval)).accepted,true);
    const done=await waitFor(path,'succeeded');
    assert.equal(done.output,allow?'模拟任务：已完成':'模拟任务：已拒绝');
    await request(path+'/approval',approval,409);
  }
  const snapshot=await request('/v1/snapshot');
  const {events}=await request('/v1/events/history?after=0');
  assert.equal(snapshot.cursor,events.at(-1).event_seq);
  assert.equal(snapshot.chats.length,2);
  assert.equal(snapshot.tasks.length,3);
  let last=0;
  for(const e of events){
    checkKeys(e,cases.eventKeys);
    assert.ok(e.event_seq>last);
    last=e.event_seq;
    assert.equal(e.protocol_version,1);
    assert.ok(e.type==='chat.updated'? e.payload.chat_id : e.type==='task.updated' && e.payload.task_id);
  }
  const received=Promise.withResolvers();
  await open(events.at(-2).event_seq,received.resolve);
  assert.deepEqual(await deadline(received.promise),events.at(-1));
}

async function sample(request,open) {
  const first=[], cancelled=[];
  let resolve;
  await Promise.all(Array.from({length:50},(_,i)=>open(0,e=>{
    if (i===0 && e.payload.version===1) resolve({event:e,time:performance.now()});
  })));
  for(let i=0;i<50;i++) {
    const next=new Promise(r=>{resolve=r;});
    const start=performance.now();
    const turn=await request('/v1/chats',{request_id:'perf-'+i,prompt:'hold'},202);
    const {event,time}=await deadline(next);
    assert.equal(event.payload.chat_id,turn.id);
    first.push(time-start);
    const beforeCancel=performance.now();
    const end=await request('/v1/chats/'+turn.id+'/cancel',{});
    assert.equal(end.status,'cancelled');
    cancelled.push(performance.now()-beforeCancel);
  }
  return {first,cancelled};
}

async function checkBackground(request){
  const path='/v2/background/policy';
  const initial=await request(path);
  assert.equal(initial.enabled,false);
  const {standard}=await request('/v2/background/presets');
  standard.daily=2;
  standard.routes.memory.limit=2;
  standard.routes.reflection.limit=0;
  standard.routes.research.limit=0;
  const saved=await request(path,standard,200,{},'PUT');
  assert.equal(saved.enabled,true);
  await request(path,standard,409,{},'PUT');
  for(const [index,status] of ['succeeded','succeeded','blocked'].entries()){
    const job={request_id:'quota-'+index,category:'memory',scenario:'single'};
    let result=await request('/v2/demo/runs',job,202);
    for(let i=0;i<100 && result.status==='running';i++){
      await delay(15);
      result=await request('/v2/runs/'+result.id);
    }
    assert.equal(result.status,status);
    if(status==='blocked') assert.equal(result.reason,'daily');
    assert.equal((await request('/v2/demo/runs',job,202)).id,result.id);
    console.log('background',index+1,result.model,status,result.reason??'');
  }
  const usage=await request('/v2/usage');
  assert.equal(usage.today,2);
  assert.equal(usage.held_today,0);
  assert.equal((await request('/v1/chats',cases.message,202)).status,'running');
  console.log('background quota: 2/2, foreground accepted');
}

if (process.argv.includes('--bench-local-stream')) {
  assert.deepEqual(process.argv.slice(2),['--bench-local-stream']);
  const { benchmarkModel } = await import('./bench-local-stream.mjs');
  const rows = await benchmarkModel(run=>withHost(dir=>native(dir,true),run));
  await new Promise((done,fail)=>process.stdout.write(JSON.stringify(rows)+'\n',err=>err?fail(err):done()));
  process.exit(0);
}

// Only use paths to trusted builds. The pairing report contains version
// metadata, timing samples and digests, never executable paths or credentials.
if(process.argv.includes('--bench-upgrade')){
  const [flag,oldPath,newPath,output,...extra]=process.argv.slice(2);
  assert.ok(flag==='--bench-upgrade' && !extra.length &&
    [oldPath,newPath,output].every(file=>file && !file.startsWith('-')),
    'Use --bench-upgrade with trusted 0.9 and 0.11 desktop executables and a new output folder');
  const programs={legacy:resolve(oldPath),native:resolve(newPath)};
  const inspect=async path=>{
    const {stdout}=await promisify(execFile)(path,['--version'],{
      env:{},encoding:'utf8',timeout:10000,maxBuffer:4096,windowsHide:true,
    });
    return {version:stdout.trim(),sha256:createHash('sha256').update(await readFile(path)).digest('hex')};
  };
  const profile=desktopPair(await inspect(programs.legacy),await inspect(programs.native));
  const run=(host,fn)=>withHost(dir=>native(dir,false,programs[host]),(request,open,device,db)=>{
    recordPersistence(profile,host,db);
    return fn(request,open,device);
  });
  for(const host of ['legacy','native'])await run(host,verify);
  await pairedBenchmark(resolve(output),host=>run(host,sample),profile);
  process.exit(0);
}

// Isolate the native service for alternating old/new binary measurements.
// Run each comparison on an otherwise idle host, using PA_DEMO_EXE.
if (process.argv.includes('--bench-paired') || process.argv.includes('--bench-paired-full')) {
  const flags=process.argv.slice(2);
  assert.ok(flags.length===2 && ['--bench-paired','--bench-paired-full'].includes(flags[0]) && flags[1] && !flags[1].startsWith('-'),
    'Use --bench-paired or --bench-paired-full with one new output folder');
  const persistence={mode:flags[0]==='--bench-paired'?'original':'full-diagnostic'};
  const run=(host,fn)=>withHost(host==='legacy'?dir=>legacy(dir,persistence.mode):native,
    (request,open,device,profile)=>{
      recordPersistence(persistence,host,profile);
      return fn(request,open,device);
    });
  for (const host of ['legacy','native']) await run(host,verify);
  console.log('Observed SQLite settings',persistence);
  await pairedBenchmark(resolve(flags[1]),host=>run(host,sample),persistence);
  process.exit(0);
}
const nativeBenchOnly=process.argv.includes('--bench-native');
for (const start of nativeBenchOnly ? [native] : [legacy,native]){
  await withHost(start,verify);
  console.log(start.name,'v1 HTTPS/WSS contract passed');
  if (nativeBenchOnly || process.argv.includes('--bench')){
    const a=await withHost(start,sample);
    const b=await withHost(start,sample);
    for(const key of Object.keys(a)){
      const all=a[key].concat(b[key]).sort((x,y)=>x-y);
      console.log(start.name,key,'n='+all.length,'p50='+all[49].toFixed(2)+'ms','p95='+all[94].toFixed(2)+'ms');
    }
  }
}
if (nativeBenchOnly) process.exit(0);
await withHost(native,checkBackground);

async function checkDreams(request, deep) {
  const catalog = await request('/v2/models');
  if (deep) {
    assert.deepEqual(catalog.chat_models,['deepseek/deepseek-flash']);
    assert.deepEqual(catalog.models,['builtin/extractive']);
  }
  const source = await request('/v2/dreams/sources',{request_id:'dream-input',category:'memory',text:'我喜欢无糖咖啡'},202);
  const {light}=await request('/v2/background/presets');
  light.dream_enabled=true;
  light.dream_at=new Date(Date.now()+8*3600000).toISOString().slice(11,16);
  await request('/v2/background/policy',light,200,{},'PUT');
  let item;
  for(let i=0;i<120;i++) {
    [item]=await request('/v2/memories');
    if (item) break;
    await delay(25);
  }
  assert.equal(item?.state,'pending');
  const [original]=await request('/v2/runs/'+item.run_id+'/sources');
  assert.equal(original.id,source.id);
  const approved=await request('/v2/memories/'+item.id,{version:item.version,text:'我偏爱燕麦咖啡'},200,{},'PUT');
  assert.equal(approved.state,'confirmed');
  // Only the offline demo receives chat. The DeepSeek credential is a dummy.
  if (!deep) {
    const turn=await request('/v1/chats',{request_id:'recall',prompt:'咖啡喝什么',use_memory:true},202);
    let current=turn;
    for (let i=0;i<90 && current.status==='running';i++) {
      await delay(25);
      current=await request('/v1/chats/'+turn.id);
    }
    assert.equal(current.status,'succeeded');
    assert.ok(current.output.includes('燕麦咖啡'));
  }
  await request('/v2/memories/'+item.id+'/commands',{action:'delete'});
  assert.deepEqual(await request('/v2/memories'),[]);
  assert.deepEqual(await request('/v2/runs/'+item.run_id+'/sources'),[]);
  assert.equal((await request('/v2/usage')).today,1);
}
await withHost(native, request=>checkDreams(request,false));
await withHost(dir=>native(dir,'deepseek'), request=>checkDreams(request,true));
console.log('Dreaming, provenance, approval, recall and forgetting passed. DeepSeek configured without cloud traffic.');

// Explicit host limits expose Flash, but this test never grants an executing
// cloud route. Research reads a synthetic local fixture only.
await withHost(dir=>native(dir,'controlled'), async request=>{
  const {price,host,models}=await request('/v2/models');
  assert.deepEqual(models,['builtin/extractive','deepseek/deepseek-flash']);
  assert.equal(price.reserve_micro,2105344);
  assert.equal(price.currency,'CNY');
  assert.equal(host.library,true);
  assert.equal(host.daily_fen,500);
  const path='/v2/background/policy';
  const {standard}=await request('/v2/background/presets');
  assert.equal(standard.routes.research.model,'builtin/extractive');
  const unsafe=structuredClone(standard);
  unsafe.routes.research.model=price.model;
  await request(path,unsafe,400,{},'PUT');
  Object.assign(unsafe,{price_id:price.id,daily_fen:300,monthly_fen:1000,library_daily:1});
  await request(path,unsafe,400,{},'PUT');
  standard.library_daily=1;
  const saved=await request(path,standard,200,{},'PUT');
  for (const [id,expected] of [['first','succeeded'],['next','blocked']]) {
    const job={request_id:id,category:'research',note:'咖啡品种',version:saved.version};
    let result=await request('/v2/runs',job,202);
    for(let i=0;i<100 && result.status==='running';i++) {
      await delay(15);
      result=await request('/v2/runs/'+result.id);
    }
    assert.equal(result.status,expected);
    if(id==='first') assert.match(result.output,/beans\.md/);
    else assert.equal(result.reason,'library_daily');
  }
  const usage=await request('/v2/usage');
  assert.equal(usage.library_today,1);
  assert.equal(usage.month_micro,0);
  assert.equal(usage.today,1);
});
console.log('CNY consent gates and offline library quota passed, cloud spending zero');

// Optional live-mode smoke test. Bind our own server before launching the
// companion. Refuse an occupied port so an installed Ollama never sees tests.
if (process.argv.includes('--local-fixture')) {
  let generations = 0;
  const mock = http.createServer(async (req, res) => {
    let data = '';
    req.setEncoding('utf8');
    for await (const part of req) data += part;
    if (req.method !== 'POST' || !data.includes('"model":"pa-fixture:1"')) {
      res.writeHead(404).end();
      return;
    }
    if (req.url === '/api/show') {
      res.end(JSON.stringify({model_info:{'general.architecture':'fixture'}}));
      return;
    }
    if (req.url !== '/api/chat') {
      res.writeHead(404).end();
      return;
    }
    generations++;
    res.write(JSON.stringify({message:{content:'模拟器'},done:false})+'\n');
    res.end(JSON.stringify({message:{content:'回答'},done:true,done_reason:'stop'})+'\n');
  });
  mock.listen(11434,'127.0.0.1');
  await once(mock,'listening');
  try {
    await withHost(dir=>native(dir,true), async (request,open) => {
      const {demo,models,chat_models} = await request('/v2/models');
      assert.equal(demo,false);
      assert.deepEqual(models,['ollama/pa-fixture:1']);
      assert.deepEqual(chat_models,models);
      await request('/v1/chats',cases.message,400);
      await request('/v1/tasks',cases.message,403);
      const path='/v2/background/policy';
      const {light}=await request('/v2/background/presets');
      const saved=await request(path,light,200,{},'PUT');
      const job={request_id:'run',category:'memory',version:saved.version,note:'test note'};
      await request('/v2/runs',job,202);
      const waitFor = async (path, field) => {
        for (let i=0;i<100;i++) {
          const value=await request(path);
          const result=field ? value[field] : value;
          if (result.status==='succeeded') {
            assert.equal(result.output,'模拟器回答');
            return;
          }
          await delay(20);
        }
        throw Error('Missing live fixture response');
      };
      await waitFor('/v2/runs/latest','run');
      await request('/v2/runs',job,202);
      const events=[];
      await open(0,event=>events.push(event));
      const turn=await request('/v1/chats',{...cases.message,model_id:chat_models[0]},202);
      await waitFor('/v1/chats/'+turn.id);
      for(let i=0;i<100 && !events.some(e=>e.payload.status==='succeeded');i++) await delay(10);
      assert.ok(events.some(e=>e.payload.chat_id===turn.id && e.payload.status==='succeeded'));
      assert.equal((await request('/v2/usage')).today,1);
      assert.equal(generations,2);
      console.log('live HTTPS/WSS and local Ollama fixture passed, 1 analysis + 1 chat');
    });
  } finally {
    mock.close();
    mock.closeAllConnections();
  }
}
