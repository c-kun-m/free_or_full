import test from 'node:test';
import assert from 'node:assert/strict';
import { order, summarize } from './bench-v1.mjs';

function samples(){
  const make = v => ({first:Array(50).fill(10),cancelled:Array(50).fill(v)});
  return Array.from({length:10},(_,i)=>({
    round:i+1,sequence:order(i+1),
    samples:{legacy:[make(2),make(2)],native:[make(2.2),make(2.2)]},
  }));
}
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
