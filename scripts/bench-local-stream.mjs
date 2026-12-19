// Isolated test bridge only. Translate a fixed set of public synthetic prompts
// from the Go host's local Ollama protocol to the temporary llama.cpp process.
import assert from 'node:assert/strict';
import http from 'node:http';
import { once } from 'node:events';
import { createInterface } from 'node:readline';

export const prompts = [
  '只回答两个字，天空晴朗时通常是什么颜色？',
  '把“明天九点开会，带纸笔，提前十分钟到”整理成一句简短的中文提醒，保留时间。',
  '给第一次去公园野餐的人三条建议，每条一行，每条不超过十五个汉字，不写开头和结尾。'
];

async function generate(port, key, trial, res) {
  const request = http.request({
    agent:false, host:'127.0.0.1', port, path:'/v1/chat/completions', method:'POST',
    headers:{'content-type':'application/json',authorization:'Bearer '+key},
  });
  request.setTimeout(45000, () => request.destroy(new Error('local inference timeout')));
  res.once('close', () => { if (!res.writableEnded) request.destroy(); });
  const ready = once(request,'response');
  request.end(JSON.stringify({
    model:'evaluation',messages:[{role:'user',content:prompts[trial.index]}],stream:true,
    stream_options:{include_usage:true},temperature:0.2,seed:601,max_tokens:128,
    cache_prompt:false,chat_template_kwargs:{enable_thinking:false},
  }));
  const [body] = await ready;
  assert.equal(body.statusCode,200);
  res.writeHead(200,{'Content-Type':'application/x-ndjson'});
  let reason, usage, ended=false;
  for await (const line of createInterface({input:body,crlfDelay:Infinity})) {
    if (!line.startsWith('data:')) continue;
    const frame = line.slice(5).trim();
    if (frame==='[DONE]') {ended=true;break;}
    const event = JSON.parse(frame);
    if (event.usage) usage=event.usage;
    for (const choice of event.choices) {
      assert.ok(!choice.delta?.tool_calls);
      const text = choice.delta?.content ?? '';
      if (text) {
        if (text.trim() && !trial.firstChunk) trial.firstChunk=performance.now();
        trial.text+=text;
        assert.ok(trial.text.length<=16384);
        res.write(JSON.stringify({message:{content:text},done:false})+'\n');
      }
      if (choice.finish_reason) reason=choice.finish_reason;
    }
  }
  assert.ok(ended && reason==='stop' && trial.firstChunk && usage?.prompt_tokens>0 && usage?.completion_tokens>0);
  trial.input=usage.prompt_tokens;
  trial.output=usage.completion_tokens;
  res.end(JSON.stringify({message:{content:''},done:true,done_reason:'stop'})+'\n');
}

// The POST receipt is cached just like a client acceptance. Read the chat
// record on a newer event, waiting through the matching terminal event even
// if an earlier read already returned a newer version.
export async function readDelivery(trial, request, next, now=()=>performance.now()) {
  const start=now();
  const path='/v1/chats';
  let record=await request(path,{request_id:'stream-'+trial.index,model_id:'ollama/pa-fixture:1',
    prompt:prompts[trial.index]},202);
  const id=record.id;
  assert.ok(id && record.version===1 && record.status==='running' && record.output==='');
  let first, finished, reads=0;
  for (let version=1; ;version++) {
    const {payload}=await next();
    assert.equal(payload.chat_id,id);
    assert.equal(payload.version,version);
    if (version>record.version) {
      const updated=await request(path+'/'+id);
      const at=now();
      reads++;
      assert.equal(updated.id,id);
      assert.ok(updated.version>=version && updated.output.startsWith(record.output));
      record=updated;
      if (!first && record.output.trim()) first=at;
      if (record.status!=='running') finished=at;
    }
    if (version===record.version && record.status!=='running') {
      assert.equal(payload.status,'succeeded');
      assert.equal(record.status,'succeeded');
      break;
    }
  }
  assert.equal(record.output,trial.text);
  assert.ok(first && trial.firstChunk>=start && first>=trial.firstChunk && finished>=first);
  assert.ok(trial.input>0 && trial.output>0 && trial.output<=128);
  return {id:'L0'+(1+trial.index),prompt:prompts[trial.index],answer:record.output,
    input_tokens:trial.input,output_tokens:trial.output,reads,versions:record.version,
    upstream_ms:trial.firstChunk-start,delivery_ms:first-trial.firstChunk,first_ms:first-start,
    complete_ms:finished-start};
}

export async function benchmarkModel(withGo) {
  // Read the temporary loopback session through the pipe, not the command
  // line or the subprocess environment. Never log it or include it in output.
  let message='';
  for await(const part of process.stdin) {message+=part;assert.ok(message.length<1024);}
  const {port,key}=JSON.parse(message);
  assert.ok(Number.isInteger(port) && port>=1024 && port<=65535 && /^[a-f0-9]{64}$/.test(key));
  let current, seen=0;
  const bridge=http.createServer(async (req,res)=>{
    try {
      let data='';
      for await (const part of req.setEncoding('utf8')) {data+=part;assert.ok(data.length<8192);}
      const body=JSON.parse(data);
      assert.ok(req.method==='POST' && body.model==='pa-fixture:1');
      if (req.url==='/api/show') {
        res.end(JSON.stringify({model_info:{'general.architecture':'fixture'}}));
        return;
      }
      assert.ok(req.url==='/api/chat' && body.stream===true && current && !current.called);
      assert.deepEqual(body.messages,[{role:'user',content:prompts[current.index]}]);
      current.called=true;
      seen++;
      await generate(port,key,current,res);
    } catch {
      if (!res.headersSent) res.writeHead(400).end();
      else res.destroy();
    }
  });
  // An existing listener must never receive these tests.
  bridge.listen(11434,'127.0.0.1');
  await once(bridge,'listening');
  try {
    return await withGo(async (request,open)=>{
      const queue=[], rows=[];
      let wake;
      await open(0,e=>{queue.push(e);wake?.();});
      const next=async()=>{
        if (!queue.length) {
          await new Promise((resolve,reject)=>{
            const timer=setTimeout(()=>reject(Error('missing reply event')),45000);
            wake=()=>{clearTimeout(timer);wake=undefined;resolve();};
          });
        }
        return queue.shift();
      };
      for (const index of prompts.keys()) {
        current={index,text:'',called:false};
        rows.push(await readDelivery(current,request,next));
        current=null;
      }
      assert.equal(seen,prompts.length);
      return rows;
    });
  } finally {
    bridge.close();
    bridge.closeAllConnections();
  }
}
