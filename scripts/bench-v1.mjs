// Independent of the service, the model and the clock. A round is two fresh
// servers per implementation, 50 serial requests per server, 50 WSS clients.
import assert from 'node:assert/strict';
import { mkdir, readFile, readdir, writeFile } from 'node:fs/promises';
import { join } from 'node:path';

const metrics = ['first', 'cancelled'];
const hosts = ['legacy', 'native'];
export const order = round => round % 2 === 1 ? [...hosts] : [...hosts].reverse();

// Pin the original legacy configuration for the acceptance series. A second,
// clearly labelled diagnostic may raise the legacy connection to FULL.
// Never pool those results or accept them as an alternative release gate.
export function recordPersistence(profile, host, setting) {
  assert.ok(hosts.includes(host));
  assert.ok(['original','full-diagnostic','desktop-upgrade'].includes(profile.mode));
  assert.equal(setting?.journal,'wal');
  const {initial,synchronous}=setting;
  assert.ok(Number.isInteger(initial) && initial>=1 && initial<=3);
  const level=host==='legacy' && profile.mode==='original'?initial:2;
  assert.equal(synchronous,level);
  assert.ok(synchronous>=initial);
  if(host==='native' || profile.mode==='desktop-upgrade')assert.equal(initial,2);
  if(profile[host])assert.deepEqual(profile[host],setting);
  else profile[host]={journal:'wal',initial,synchronous};
}

// Use the same pairing and quantile method, with both sides running native
// demo binaries. Keep their identities explicit in every saved round.
export function desktopPair(oldBuild,newBuild){
  const parse=(build,expected)=>{
    const match=/^Phone Assistant (\d+\.\d+\.\d+) (windows\/amd64|darwin\/(?:arm64|amd64)) ([0-9a-f]{12})$/.exec(build.version);
    assert.ok(match && match[1]===expected,'Expected a clean desktop release '+expected);
    assert.match(build.sha256,/^[a-f0-9]{64}$/);
    return {version:match[1],platform:match[2],revision:match[3],sha256:build.sha256};
  };
  const legacy=parse(oldBuild,'0.9.0'), native=parse(newBuild,'0.10.0');
  assert.equal(legacy.platform,native.platform);
  assert.notEqual(legacy.revision,native.revision);
  assert.notEqual(legacy.sha256,native.sha256);
  return {mode:'desktop-upgrade',builds:{legacy,native}};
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

// Replay uses only the anonymous round arrays. The binaries are never executed.
export function replayDesktop(rounds,summary){
  const {node,platform,arch,persistence}=summary;
  assert.match(node,/^v\d+\.\d+\.\d+$/);
  const {legacy,native}=persistence.builds;
  const build=x=>({version:'Phone Assistant '+[x.version,x.platform,x.revision].join(' '),sha256:x.sha256});
  const profile=desktopPair(build(legacy),build(native));
  const target={win32:'windows',darwin:'darwin'}[platform]+'/'+{x64:'amd64',arm64:'arm64'}[arch];
  assert.equal(target,native.platform);
  for(const host of hosts){
    assert.deepEqual(Object.keys(persistence[host]).sort(),['initial','journal','synchronous']);
    recordPersistence(profile,host,persistence[host]);
  }
  assert.deepEqual(profile,persistence);
  for(const row of rounds){
    assert.deepEqual(Object.keys(row).sort(),['persistence','round','samples','sequence']);
    assert.deepEqual(Object.keys(row.samples).sort(),hosts);
    assert.deepEqual(row.persistence,profile);
  }
  const verified={schema:1,node,platform,arch,connections:50,unit:'ms',rounds:10,persistence,...summarize(rounds)};
  assert.deepEqual(summary,verified);
  return verified;
}

if(import.meta.main){
  const [flag,dir,...more]=process.argv.slice(2);
  assert.ok(flag==='--replay-upgrade' && dir && !more.length,'Use --replay-upgrade with a completed timing folder');
  const files=Array.from({length:10},(_,i)=>'round-'+String(i+1).padStart(2,'0')+'.json');
  assert.deepEqual((await readdir(dir)).filter(s=>s.startsWith('round-')).sort(),files);
  const load=async name=>JSON.parse(await readFile(join(dir,name),'utf8'));
  const checked=replayDesktop(await Promise.all(files.map(load)),await load('summary.json'));
  for(const key of metrics)console.log('Verified',key,checked[key].medianP95);
}
