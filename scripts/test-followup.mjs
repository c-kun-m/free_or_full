import assert from 'node:assert/strict';
import {test} from 'node:test';
import {summarize} from './eval-followup.mjs';

function samples() {
  return Array.from({length:40},(_,i) => {
    const pair = 1 + Math.floor(i/2);
    const ackMs = pair;
    return {pair, signal:(pair+i%2)%2===0, stable:true,
      partialChars:3, partialVersion:2, stopVersion:3, partialMs:41, ackMs,
      submitGapMs:0.004, nextMs:40, stopToNextMs:ackMs+40.004, completeMs:40,
      completeAtFirstRead:true, answer:String(730+pair), correct:true};
  });
}

test('alternating stop paths retain bad answers and separate the time to the next response', () => {
  const data = samples();
  data[0].correct=false;
  data[0].answer='the answer is 731';
  const report=summarize(data);
  assert.equal(report.http.correct,19);
  assert.equal(report.signal.correct,20);
  assert.deepEqual(report.signal.ackMs,{n:20,p50:10,p95:19,max:20});
  assert.equal(report.http.completeAtFirstRead,20);
  assert.equal(report.http.stopToNextMs.p50,50.004);
});

test('stop reports require every pair, reconciled timestamps and a stable later revision', () => {
  for (const change of [{stable:false},{pair:2},{signal:true},{partialVersion:1},{partialChars:0},
    {partialMs:NaN},{nextMs:45},{stopToNextMs:41.007},{answer:'999'},{correct:1},
    {ackMs:true},{stopVersion:2},{submitGapMs:-1},{completeAtFirstRead:0}]) {
    const data=samples();
    Object.assign(data[0],change);
    assert.throws(() => summarize(data));
  }
  assert.throws(() => summarize(samples().slice(1)));
});
