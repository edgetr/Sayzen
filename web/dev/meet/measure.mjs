// Synthetic only. Accelerated notebook replay plus a short sample of the entire idle session.
import { execFileSync } from 'node:child_process';
import { launch } from './session.mjs';
import { evidence } from './evidence.mjs';
import { setTimeout as delay } from 'node:timers/promises';
import assert from 'node:assert/strict';
import { existsSync } from 'node:fs';

// Darwin's rusage_info_v0 reports physical footprint, excluding clean shared mappings.
function footprint(pid) {
  if (process.platform !== 'darwin') return undefined;
  const code = `
import ctypes as c, sys
lib = c.CDLL("/usr/lib/libproc.dylib")
buf = (c.c_uint64 * 12)()
total = 0
for p in sys.argv[1:]:
    if lib.proc_pid_rusage(int(p), 0, c.byref(buf)) != 0:
        sys.exit(1)
    total += buf[9]
print(round(total / 1048576))`;
  try { return Number(execFileSync('python3',['-c',code,...pid.map(String)],{encoding:'utf8'})); }
  catch { return undefined; }
}

let profile;
const s = await launch({headless:!process.argv.includes('--headed'), manual:true,
  provider:{selection:'Fixture chat / Fixture notes', generate:async () => 'Synthetic reply.'}});
try {
  await s.page.click('#join');
  await s.page.waitForSelector('#start');
  await s.page.click('#start');
  await s.page.waitForSelector('#work');
  assert.ok(s.assistant.enabled);
  const browser = await s.browser.newBrowserCDPSession();
  const {processInfo} = await browser.send('SystemInfo.getProcessInfo');
  const owner = processInfo.find(p => p.type === 'browser');
  const args = execFileSync('ps',['-ww','-o','command=', '-p',String(owner.id)],{encoding:'utf8'});
  profile = args.match(/--user-data-dir=(\S+)/)?.[1];
  const disk = () => profile ? Number.parseInt(execFileSync('du',['-sk',profile],{encoding:'utf8'}),10) : null;
  console.log('Temp profile KiB before', disk());
  async function sample() {
    const {processInfo} = await browser.send('SystemInfo.getProcessInfo');
    const pid = [process.pid, ...processInfo.map(p => p.id)];
    const rss = execFileSync('ps',['-o','rss=', '-p',pid.join(',')],{encoding:'utf8'}).trim().split(/\s+/).map(Number);
    return {cpu:processInfo.reduce((total,p) => total + p.cpuTime, 0) + Object.values(process.cpuUsage()).reduce((a,b)=>a+b)/1e6,
      rssMiB:Math.round(rss.reduce((a,b)=>a+b)/1024), time:performance.now(), footprintMiB:footprint(pid)};
  }
  // Stress accessibility-tree scans without real participants or media.
  await s.guest.page.evaluate(() => {
    for (let i = 0; i < 100; i++) {
      const tile = document.createElement('div');
      tile.dataset.participantId = String(i);
      for (let j = 0; j < 36; j++) tile.append(document.createElement(j ? 'span' : 'button'));
      document.body.append(tile);
    }
  });
  await delay(8000);
  const before = await sample();
  await delay(5000);
  const after = await sample();
  console.log('5s idle, Chrome + Node, % one core', ((after.cpu-before.cpu)*100000/(after.time-before.time)).toFixed(2),
    'summed RSS MiB (includes shared pages)',after.rssMiB,'physical footprint MiB',after.footprintMiB);
  const result = await s.page.evaluate(() => {
    const times = [];
    const lines = ['We agreed to use the new schedule.', 'I will send the plan on Friday.',
      'Is there any new feedback from the team?', 'That change came in shortly after lunch.'];
    // Three hours, one turn per six seconds. Bootstrap history in batches, measure single changes at the end.
    for (let n = 0; n < 1800;) {
      const count = n < 1740 ? 60 : 1;
      const patch = Array.from({length:count}, () => {
        const start = n * 6;
        return {id:String(++n),start,end:start + 4,speaker:['Maya','Theo','Lena'][n%3],text:lines[n%4]};
      });
      const begin = performance.now();
      window.update({state:'active',status:'taking',elapsed:n*6,patch});
      if (count === 1) times.push(performance.now() - begin);
    }
    times.sort((a,b) => a-b);
    return {p50:times[30],p95:times[57], rendered:document.querySelectorAll('#transcript article').length,
      last:document.querySelector('#transcript article:last-child').id};
  });
  assert.equal(result.last,'turn-1800');
  const turns = Array.from({length:1800}, (_,i) => ({
    id:String(i+1), start:i*6, end:i*6+5, speaker:['Theo','Maya','Lee'][i%3],
    text:i%4 ? 'We reviewed the release notes for item ' + i : 'I will check the revised schedule on Monday.',
  }));
  const times = [];
  for (let i = 0; i < 12; i++) {
    const start = performance.now();
    const selected = evidence(turns, i%2 ? 'Who will check the schedule?' : '');
    times.push(performance.now() - start);
    assert.ok(JSON.stringify(selected).length < 5500);
  }
  console.log('1,800 turns, excerpt selection median ms',times.sort((a,b)=>a-b)[6].toFixed(2));
  await delay(2000);
  const replay = await sample();
  console.log('3h synthetic, synchronous notebook update ms',result, 'RSS MiB',replay.rssMiB, 'physical footprint MiB',replay.footprintMiB);
  console.log('Temp profile KiB after', disk());
} finally {
  await s.browser.close();
  if (profile) console.log('Temp profile removed',!existsSync(profile));
}
