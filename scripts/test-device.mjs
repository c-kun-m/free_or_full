import assert from 'node:assert/strict';
import { readFile } from 'node:fs/promises';
import test from 'node:test';
import vm from 'node:vm';

const file = await readFile(new URL('../docs/V06_DEVICE_TEST.html',import.meta.url),'utf8');
const code = file.match(/<script id="schema">([\s\S]+?)<\/script>/)[1];
const {empty,parseRecord,paymentResult,rateLabel,watchResult} =
  vm.runInNewContext(code + '\n({empty,parseRecord,paymentResult,rateLabel,watchResult})');

test('all real payments including silent ones belong in the denominator',()=>{
  const {pay}=empty();
  assert.equal(paymentResult(pay).counted,0);
  pay[0]=['10','6','6'];
  const {total,readable,correct}=paymentResult(pay);
  assert.equal(rateLabel(correct,total),'60%');
  assert.equal(rateLabel(correct,readable),'100%');
  pay[1]=['4','0','0'];
  assert.equal(paymentResult(pay).total,14);
  assert.equal(rateLabel(0,0),'—');
  assert.equal(rateLabel(0,1),'0%');
  assert.equal(rateLabel(1,99999),'<0.1%');
  assert.equal(rateLabel(99998,99999),'>99.9%');
  for(const row of [['0','1','0'],['3','2','3'],['1','','0'],['3','1','-1'],['10','3','1.5']]){
    pay[1]=row;
    assert.equal(paymentResult(pay).ready,false);
  }
});

test('device worksheet only imports its count and option schema',()=>{
  const sheet=empty();
  assert.equal(sheet.watch.length,18);
  assert.equal(new Set(sheet.watch.map(row=>row[0])).size,18);
  assert.deepEqual(parseRecord(JSON.stringify(sheet)),sheet);
  for(const corrupt of [
    s=>s.watch.pop(),s=>s.watch[0][0]='W02',s=>s.watch[0][1]=true,
    s=>s.watch[0][1]=5,s=>s.watch[0][1]=-1,s=>s.pay[0][0]='123456',
    s=>s.extra[1]='12.5',s=>s.pay[0][0]='<script>',s=>s.note='private',s=>s.source='1'
  ]){
    const bad=empty();
    corrupt(bad);
    assert.throws(()=>parseRecord(JSON.stringify(bad)));
  }
  assert.ok(file.includes("connect-src 'none'"));
  assert.doesNotMatch(file,/\b(fetch|XMLHttpRequest|WebSocket|localStorage|indexedDB|innerHTML)\b/);
});

test('hidden reminders flag visible titles and spoken text on either device',()=>{
  for(const row of empty().watch.filter(r=>r[0].startsWith('W06'))){
    assert.ok(!watchResult(row).issue&&!watchResult(row).done);
    const safe=[row[0],2,1,3,2,1,4,1,2];
    assert.ok(!watchResult(safe).issue&&watchResult(safe).done);
    for(const [key,value] of [[1,1],[4,1],[3,1],[3,2],[6,1],[6,2],[7,2],[8,1]]){
      const changed=safe.slice();
      changed[key]=value;
      assert.equal(watchResult(changed).issue,true);
    }
  }
});

const fieldPage=await readFile(new URL('../docs/V010_FIELD_TEST.html',import.meta.url),'utf8');
const field=vm.runInNewContext(fieldPage.match(/<script id="schema">([\s\S]+?)<\/script>/)[1]+
  '\n({ids,trialIDs,blank,tally,ratio,parseSheet})');

test('field results cannot count absent or blocked observations as passes',()=>{
  const d=field.blank();
  assert.equal(field.ids.length,15);
  assert.equal(new Set(field.ids).size,15);
  assert.equal(new Set(field.trialIDs).size,4);
  assert.deepEqual({...field.tally(d)},{todo:15,pass:0,fail:0,blocked:0});
  d.checks.A4='blocked';
  d.checks.B1='fail';
  d.checks.C1='pass';
  assert.deepEqual({...field.tally(d)},{todo:12,pass:1,fail:1,blocked:1});
  d.trials.city=[1,2];
  d.trials.quiet=[3,1];
  assert.equal(JSON.stringify(field.parseSheet(JSON.stringify(d))),JSON.stringify(d));
});

test('the negative control is a false-positive fraction, never a perfect score by default',()=>{
  for(const key of field.trialIDs)assert.equal(field.ratio(key,[0,0]),'暂无');
  assert.equal(field.ratio('city',[1,2]),'1/3 · 33.3%');
  assert.equal(field.ratio('near',[3,1]),'3/4 · 75%');
  assert.equal(field.ratio('quiet',[3,1]),'1/4 · 25%');
  assert.equal(field.ratio('quiet',[8,0]),'0/8 · 0%');
  assert.equal(field.ratio('resume',[0,1]),'0/1 · 0%');
  assert.equal(field.ratio('resume',[9999,1]),'9999/10000 · >99.9%');
  assert.equal(field.ratio('city',[1,9999]),'1/10000 · <0.1%');
});

test('field imports whitelist identifiers, enumerated choices and bounded counts',()=>{
  for(const mutate of [
    d=>d.format='simulator',d=>d.comment='private',d=>d.checks.source='outside',
    d=>delete d.checks.A1,d=>d.checks.C1=true,d=>d.checks.C1=['pass'],
    d=>d.checks.B1='__proto__',d=>d.checks.A5='toString',d=>d.checks.B5='<img>',
    d=>delete d.trials.near,d=>d.trials.unknown=[0,0],d=>d.trials.city=null,
    d=>d.trials.city=[0,1,2],d=>d.trials.resume=[1.2,2],d=>d.trials.quiet=[-1,2],
    d=>d.trials.quiet=[false,true],d=>d.trials.near=['1',0],d=>d.trials.near=[10000,0],
  ]){
    const d=field.blank();
    mutate(d);
    assert.throws(()=>field.parseSheet(JSON.stringify(d)));
  }
  const valid=JSON.stringify(field.blank());
  assert.throws(()=>field.parseSheet(' '.repeat(4096)+valid));
  assert.throws(()=>field.parseSheet('{"__proto__":{},'+valid.slice(1)));
  assert.throws(()=>field.parseSheet('{'));
  assert.match(fieldPage,/connect-src 'none'/);
  assert.doesNotMatch(fieldPage,/\b(?:fetch|XMLHttpRequest|WebSocket|sendBeacon|localStorage|sessionStorage|geolocation|indexedDB)\b/);
});
