// Independent of the service, the model and the clock. A round is two fresh
// servers per implementation, 50 serial requests per server, 50 WSS clients.
import assert from 'node:assert/strict';
import { mkdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

const metrics = ['first', 'cancelled'];
const hosts = ['legacy', 'native'];
export const order = round => round % 2 === 1 ? [...hosts] : [...hosts].reverse();

// Pin the original legacy configuration for the acceptance series. A second,
// clearly labelled diagnostic may raise the legacy connection to FULL.
// Never pool those results or accept them as an alternative release gate.
export function recordPersistence(profile, host, setting) {
  assert.ok(hosts.includes(host));
  assert.ok(['original','full-diagnostic'].includes(profile.mode));
  assert.equal(setting?.journal,'wal');
  const {initial,synchronous}=setting;
  assert.ok(Number.isInteger(initial) && initial>=1 && initial<=3);
  const level=host==='legacy' && profile.mode==='original'?initial:2;
  assert.equal(synchronous,level);
  assert.ok(synchronous>=initial);
  if(host==='native')assert.equal(initial,2);
  if(profile[host])assert.deepEqual(profile[host],setting);
  else profile[host]={journal:'wal',initial,synchronous};
}

function median(values) {
  const s = [...values].sort((a,b) => a-b);
  return (s[Math.floor((s.length-1)/2)]+s[Math.floor(s.length/2)])/2;
}

function distribution(values) {
  const s = [...values].sort((a,b) => a-b);
  const p = q => s[Math.ceil(s.length*q)-1];
  const d = {n:s.length,p50:p(.50),p95:p(.95),max:s.at(-1)};
  if(s.length>=1000) d.p99=p(.99);
  return d;
}

export function summarize(rounds) {
  assert.equal(rounds.length,10);
  const summary={};
  for (const key of metrics) {
    const all={legacy:[],native:[]};
    const perRound=rounds.map(({round,sequence,samples},index)=>{
      assert.equal(round,index+1);
      assert.deepEqual(sequence,order(round));
      const result={round};
      for(const host of hosts) {
        const pair=samples[host];
        assert.equal(pair.length,2);
        const values=pair.flatMap(group=>{
          assert.deepEqual(Object.keys(group).sort(),['cancelled','first']);
          assert.ok(Array.isArray(group[key]));
          assert.equal(group[key].length,50);
          assert.ok(group[key].every(x=>Number.isFinite(x) && x>0));
          return group[key];
        });
        assert.equal(values.length,100);
        all[host].push(...values);
        result[host]=distribution(values);
      }
      return result;
    });
    const m = host => median(perRound.map(r=>r[host].p95));
    const legacy=m('legacy'), native=m('native');
    const within=r=>r.native.p95<=1.10*r.legacy.p95;
    const deltas=perRound.map(r=>r.native.p95-r.legacy.p95);
    summary[key]={
      perRound, pooled:{legacy:distribution(all.legacy),native:distribution(all.native)},
      medianP95:{legacy,native,deltaMs:native-legacy,relative:native/legacy-1},
      medianPairedDeltaMs:median(deltas), roundsWithin10Percent:perRound.filter(within).length,
      within10Percent:native<=1.10*legacy,
    };
  }
  return summary;
}

// Write only the synthetic timing arrays. Keep partially completed rounds
// for diagnosis. No summary or pass is produced if either service fails.
export async function pairedBenchmark(output, sample, persistence) {
  await mkdir(output);
  const rounds=[];
  const save = (name,value) => writeFile(join(output,name),JSON.stringify(value,null,2)+'\n',{flag:'wx'});
  for(let round=1;round<=10;round++){
    const sequence=order(round);
    const samples={};
    for (const host of sequence) samples[host]=[await sample(host),await sample(host)];
    const entry={round,sequence,samples};
    if(persistence){
      assert.ok(persistence.native && persistence.legacy);
      entry.persistence=structuredClone(persistence);
    }
    await save('round-'+String(round).padStart(2,'0')+'.json',entry);
    rounds.push(entry);
    console.log('Measured paired round',round,'of 10, first host',sequence[0]);
  }
  const result = summarize(rounds);
  await save('summary.json',{schema:1,node:process.version,platform:process.platform,arch:process.arch,
    connections:50,unit:'ms',rounds:rounds.length,persistence,...result});
  for(const key of metrics) console.log(key,result[key].medianP95);
}
