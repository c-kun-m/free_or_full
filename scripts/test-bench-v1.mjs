import test from 'node:test';
import assert from 'node:assert/strict';
import { order, recordPersistence, summarize } from './bench-v1.mjs';
import { readDelivery } from './bench-local-stream.mjs';

function samples(){
  const make = v => ({first:Array(50).fill(10),cancelled:Array(50).fill(v)});
  return Array.from({length:10},(_,i)=>({
    round:i+1,sequence:order(i+1),
    samples:{legacy:[make(2),make(2)],native:[make(2.2),make(2.2)]},
  }));
}
test('storage probe keeps the original gate distinct from a matched FULL diagnostic',()=>{
  const initial={journal:'wal',initial:1,synchronous:1};
  const full={journal:'wal',initial:2,synchronous:2};
  for (const mode of ['original','full-diagnostic']){
    const probe={mode};
    recordPersistence(probe,'native',full);
    const expected=mode==='original'?initial:{...initial,synchronous:2};
    recordPersistence(probe,'legacy',expected);
    recordPersistence(probe,'legacy',expected);
    assert.deepEqual(probe,{mode,native:full,legacy:expected});
    assert.throws(()=>recordPersistence(probe,'legacy',full));
    for(const bad of [null,{...full,journal:'delete'},initial,{...full,synchronous:1},{...full,initial:1}]){
      assert.throws(()=>recordPersistence({mode},'native',bad));
    }
    assert.throws(()=>recordPersistence({mode},'legacy',{...full,synchronous:1}));
  }
  assert.throws(()=>recordPersistence({mode:'full-diagnostic'},'legacy',initial));
  assert.throws(()=>recordPersistence({mode:'original'},'legacy',{...initial,synchronous:2}));
});
test('alternates starts, calculates P95 before pooling and enforces the unrounded limit',()=>{
  const data=samples();
  assert.deepEqual(data.slice(0,2).map(x=>x.sequence),[['legacy','native'],['native','legacy']]);
  for(let i=0;i<4;i++) data[i].samples.native[0].cancelled.fill(8);
  const {cancelled:r}=summarize(data);
  assert.equal(r.pooled.native.n,1000);
  assert.equal(r.pooled.native.p99,8);
  assert.equal(r.pooled.native.p95,8);
  assert.equal(r.medianP95.native,2.2);
  assert.equal(r.roundsWithin10Percent,6);
  assert.ok(r.within10Percent);
  assert.equal(r.perRound[0].native.p99,undefined);
  data[4].samples.native[1].cancelled.fill(2.20001);
  assert.equal(summarize(data).cancelled.within10Percent,false);
});
test('partial, malformed and non-numeric timing samples are rejected',()=>{
  for(const breakIt of [
    d=>d.pop(),d=>d[1].sequence.reverse(),d=>d[3].round++,
    d=>d[1].samples.native.pop(),d=>d[3].samples.native[0].first.pop(),
    d=>d[0].samples.legacy[1].cancelled[0]=NaN,
    d=>d[2].samples.native[0].first[0]=0,
    d=>d[3].samples.legacy[1].first[0]='10',
  ]){
    const data=samples();
    breakIt(data);
    assert.throws(()=>summarize(data));
  }
});

function simulate(changes={}) {
  const rows=[
    {version:1,status:'running',output:''},
    {version:2,status:'running',output:' '},
    {version:4,status:'succeeded',output:' 蓝色'}
  ];
  const clock=[1,8,13];
  const events=[1,2,3,4];
  const trial={index:0,text:' 蓝色',firstChunk:10,input:25,output:3,...changes};
  return readDelivery(trial,async()=>({id:'turn',...rows.shift()}),async()=>{
    const version=events.shift();
    return {payload:{version,chat_id:'turn',status:version===4?'succeeded':'running'}};
  },()=>clock.shift());
}

test('counts a decoded nonblank answer and drains events overtaken by GET',async()=>{
  const row=await simulate();
  assert.equal(row.reads,2);
  assert.equal(row.versions,4);
  assert.equal(row.first_ms,12);
  assert.equal(row.delivery_ms,3);
  assert.equal(row.complete_ms,12);
});

test('rejects lost text, impossible timing and missing provider usage',async()=>{
  await assert.rejects(simulate({text:' 蓝色。'}));
  await assert.rejects(simulate({firstChunk:14}));
  await assert.rejects(simulate({input:0}));
});
