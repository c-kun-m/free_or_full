// An isolated Windows or Mac service. Only generated prompts, a loopback
// model and the release executable participate. No existing profile is used.
import assert from 'node:assert/strict';
import {spawn} from 'node:child_process';
import {createHash, X509Certificate} from 'node:crypto';
import {once} from 'node:events';
import {mkdtemp, readFile, realpath, rm, writeFile} from 'node:fs/promises';
import https from 'node:https';
import http from 'node:http';
import {tmpdir} from 'node:os';
import {basename, dirname, join, resolve} from 'node:path';
import {setTimeout as delay} from 'node:timers/promises';
import {pathToFileURL} from 'node:url';
import WebSocket from 'ws';

const model = 'qwen3-vl:2b-instruct';
const id = 'ollama/' + model;
const rounds = 20;
const expected = n => String(730 + n);
const millis = (start, end) => Number((end - start).toFixed(3));

function distribution(items) {
  const a = items.toSorted((x,y) => x-y);
  const p = fraction => a[Math.ceil(a.length*fraction)-1];
  return {n: a.length, p50: p(.50), p95: p(.95), max: a.at(-1)};
}

export function summarize(rows) {
  assert.equal(rows.length, rounds*2);
  for (const [i, row] of rows.entries()) {
    const pair = 1 + Math.floor(i/2);
    assert.equal(row.pair, pair);
    assert.equal(row.signal, (pair + i%2)%2 === 0);
    assert.equal(row.stable, true);
    assert.ok(Number.isSafeInteger(row.partialChars) && row.partialChars > 0);
    assert.ok(Number.isSafeInteger(row.partialVersion) && row.partialVersion >= 2);
    assert.ok(Number.isSafeInteger(row.stopVersion) && row.stopVersion > row.partialVersion);
    assert.equal(typeof row.completeAtFirstRead,'boolean');
    for (const name of ['partialMs','ackMs','submitGapMs','nextMs','stopToNextMs','completeMs']) {
      const v = row[name];
      assert.ok(Number.isFinite(v) && (name==='submitGapMs' ? v>=0 : v>0));
    }
    assert.ok(row.completeMs >= row.nextMs);
    assert.ok(Math.abs(row.stopToNextMs-row.ackMs-row.submitGapMs-row.nextMs) <= .00201);
    assert.equal(typeof row.answer, 'string');
    assert.equal(row.correct, row.answer.trim() === expected(pair));
  }
  function stats(group) {
    const out = {correct: group.filter(r => r.correct).length,
      completeAtFirstRead: group.filter(r => r.completeAtFirstRead).length};
    for (const metric of ['partialMs','ackMs','submitGapMs','nextMs','stopToNextMs','completeMs']) {
      out[metric] = distribution(group.map(r => r[metric]));
    }
    return out;
  }
  return {http: stats(rows.filter(r => !r.signal)), signal: stats(rows.filter(r => r.signal))};
}

function requestJSON(url, options, body, status=200) {
  const protocol = url.startsWith('https:') ? https : http;
  return new Promise((accept, reject) => {
    const req = protocol.request(url, {...options, method:body ? 'POST' : 'GET',
      headers:{...options.headers, ...(body ? {'content-type':'application/json'} : {})},
      signal:AbortSignal.timeout(90000)}, res => {
      let text = '';
      res.setEncoding('utf8');
      res.on('error', reject);
      res.on('data', chunk => {
        text += chunk;
        if (text.length>4*1024*1024) req.destroy(new Error('response too large'));
      });
      res.on('end', () => {
        try {
          if (res.statusCode !== status) throw Error('unexpected HTTP status ' + res.statusCode);
          accept(JSON.parse(text));
        } catch (err) { reject(err); }
      });
    });
    req.on('error', reject);
    req.end(body ? JSON.stringify(body) : undefined);
  });
}

async function bootstrap(dir, child, done) {
  const banner = await new Promise((accept,reject) => {
    const timer = setTimeout(() => reject(Error('service startup timeout')),15000);
    let text = '';
    child.stdout.on('data',chunk => {
      text += chunk;
      if (/Address: https:.*\n/.test(text)) { clearTimeout(timer); accept(text); }
    });
    done.then(() => { clearTimeout(timer); reject(Error('local server exited')); },
      () => { clearTimeout(timer); reject(Error('failed to start server')); });
  });
  const url = banner.match(/Address: (https:\/\/127\.0\.0\.1:\d+)\s/)[1];
  const cert = new X509Certificate(await readFile(join(dir,'live-identity.pem')));
  assert.equal(cert.fingerprint256.replaceAll(':','').toLowerCase(), banner.match(/SHA-256: (\w+)/)[1]);
  const code = banner.match(/minutes\): (\w+)/)[1];
  const ca = cert.toString();
  const {token} = await requestJSON(url+'/v1/pairings/claim',{ca},{code,name:'Interruption trial'},201);
  const headers = {authorization:'Bearer '+token};
  const agent = new https.Agent({keepAlive:true});
  const request = (path,body,expected) => requestJSON(url+path,{agent,ca,headers},body,expected);
  const socket = new WebSocket(url.replace('https:','wss:')+'/v1/events?after=0&interrupt=1',
    {ca,headers,handshakeTimeout:10000});
  try {
    await once(socket, 'open');
    const wait = track(socket);
    const {assistant} = await request('/v1/info');
    assert.equal(assistant.stop_signal, true);
    assert.equal(assistant.demo, false);
    assert.deepEqual(assistant.chat_models,[id]);
    return {socket,agent,request,wait};
  } catch (e) {
    socket.terminate();
    agent.destroy();
    throw e;
  }
}

function track(socket) {
  const versions = new Map();
  let seq = 0, notify, failure;
  const signal = err => { failure ||= err; notify?.(); };
  socket.on('error', signal);
  socket.on('close', () => signal(Error('unexpected event stream closure')));
  socket.on('message', raw => {
    try {
      const e = JSON.parse(raw.toString());
      assert.equal(e.event_seq, ++seq);
      assert.equal(e.type, 'chat.updated');
      const {chat_id,version,status} = e.payload;
      const earlier = versions.get(chat_id);
      assert.equal(version, (earlier?.version ?? 0)+1);
      assert.ok(!earlier || earlier.status === 'running');
      versions.set(chat_id, {version,status});
      notify?.();
    } catch (err) { signal(err); }
  });
  // A single sequential reader. Database reads can see a newer revision
  // than the most recent event, so compare again at the end of a turn.
  return async (chat, version, final) => {
    const deadline = performance.now()+90000;
    while ((versions.get(chat)?.version ?? 0) < version) {
      if (failure) throw failure;
      const missing = deadline-performance.now();
      if (missing<=0) throw Error('missing chat event');
      await new Promise(accept => {
        const timer = setTimeout(accept, missing);
        notify = () => { clearTimeout(timer); accept(); };
      });
      notify = undefined;
    }
    if (failure) throw failure;
    if (final) assert.deepEqual(versions.get(chat),{version,status:final});
  };
}

async function exercise({socket,request,wait}, pair, signal) {
  const path = '/v1/chats';
  const key = 'answer-'+pair+(signal?'-s':'-h');
  const before = performance.now();
  const turn = await request(path, {
    request_id:key, model_id:id,
    prompt:'请以第'+pair+'天为开头，分三十行写一份海边旅行日程，包含每一天的路线和用餐建议。'
  }, 202);
  const route = path+'/'+turn.id;
  await wait(turn.id,2);
  const partial = await request(route);
  const seen = performance.now();
  assert.equal(partial.status,'running');
  assert.ok(partial.output.trim().length > 0);
  const start = performance.now();
  if (signal) socket.send('stop '+key);
  const stopped = await request(route+'/cancel',{});
  const ack = performance.now();
  assert.equal(stopped.status,'cancelled');
  assert.equal(stopped.id,turn.id);
  assert.ok(stopped.output.startsWith(partial.output));
  const prompt = '请只回复这三个数字，不加其他内容。'+expected(pair);
  const submit = performance.now();
  const next = await request(path, {request_id:'repeat-'+key, model_id:id,
    prompt, conversation_id:turn.conversation_id}, 202);
  assert.notEqual(next.id,turn.id);
  assert.equal(next.conversation_id,turn.conversation_id);
  let first, final, end, version = 2;
  while (!final) {
    await wait(next.id,version);
    const now = await request(path+'/'+next.id);
    end = performance.now();
    if (now.output.trim()) first ??= end;
    if (now.status==='succeeded') final = now;
    else assert.equal(now.status,'running');
    version = now.version+1;
  }
  assert.ok(first);
  await wait(next.id,final.version,'succeeded');
  await wait(turn.id,stopped.version,'cancelled');
  assert.deepEqual(await request(route),stopped);
  return {
    pair, signal, stable:true, partialChars:[...partial.output].length,
    partialVersion:partial.version, stopVersion:stopped.version,
    partialMs:millis(before,seen), ackMs:millis(start,ack), submitGapMs:millis(ack,submit),
    nextMs:millis(submit,first), stopToNextMs:millis(start,first), completeMs:millis(submit,end),
    completeAtFirstRead:first===end, answer:final.output, correct:final.output.trim()===expected(pair)
  };
}

async function test(exe,folder) {
  const rows = [];
  const env = {TMP:folder, TEMP:folder, TMPDIR:folder};
  if (process.platform==='win32') env.SystemRoot = process.env.SystemRoot;
  const child = spawn(exe,['--ollama-local',model,'--listen','127.0.0.1:0','--data',folder],
    {cwd:folder,env,windowsHide:true,stdio:['ignore','pipe','ignore']});
  const closed = once(child,'close');
  let host;
  try {
    host = await bootstrap(folder,child,closed);
    for (let pair=0; pair<=rounds; pair++) {
      for (let pos=0; pos<2; pos++) {
        const sample = await exercise(host,pair,(pair+pos)%2===0);
        if (pair) rows.push(sample);
      }
      if (pair%5===0) console.log('finished pair',pair);
    }
    // After the last reply, give a late event an opportunity to arrive.
    await delay(250);
    const snapshot = await host.request('/v1/snapshot');
    assert.ok(snapshot.chats.length>0);
    for (const rec of snapshot.chats) {
      assert.ok(['cancelled','succeeded'].includes(rec.status));
      await host.wait(rec.id,rec.version,rec.status);
    }
    return {schema:1, model, warmupPairs:1, rows, summary:summarize(rows),
      binarySha256:createHash('sha256').update(await readFile(exe)).digest('hex')};
  } finally {
    host?.socket.terminate();
    host?.agent.destroy();
    child.kill();
    await closed;
  }
}

async function main() {
  if (process.argv.length!==6 || process.argv[2]!=='--confirm-offline') {
    throw Error('Usage: node scripts/eval-followup.mjs --confirm-offline <assistant> --output <new.json>');
  }
  assert.equal(process.argv[4], '--output');
  const exe = await realpath(resolve(process.argv[3]));
  const metadata = await requestJSON('http://127.0.0.1:11434/api/show',{}, {model});
  if (!metadata.model_info || metadata.remote_host || metadata.remote_model) throw Error('need local model weights');
  const base = await realpath(tmpdir());
  const folder = await mkdtemp(join(base,'pa-follow-'));
  try {
    const report = await test(exe,folder);
    await writeFile(process.argv[5],JSON.stringify(report,null,2)+'\n',{flag:'wx'});
    console.log(JSON.stringify(report.summary));
  } finally {
    const target = await realpath(folder);
    assert.ok(target===folder && dirname(target)===base && /^pa-follow-[a-zA-Z0-9]{6}$/.test(basename(target)));
    await rm(target,{recursive:true,maxRetries:5});
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  main().catch(err => {
    // Do not print request options, credentials, server logs or model content.
    console.error(err.code ?? err.name,err.stack?.split('\n').find(s => s.includes('eval-followup.mjs:'))?.trim());
    process.exitCode = 1;
  });
}
