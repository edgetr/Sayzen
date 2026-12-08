import fs from 'node:fs/promises';
const v=await(await fetch('http://127.0.0.1:9240/json/version')).json();const ws=new WebSocket(v.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);
let id=0;const pending=new Map();const events=[];ws.onmessage=e=>{const x=JSON.parse(e.data);if(x.id){pending.get(x.id)?.(x);pending.delete(x.id)}else if(x.method==='Tracing.dataCollected')events.push(...x.params.value);else if(x.method==='Tracing.tracingComplete'){fs.writeFile('D:/dev/tools/performance-next/frame-map-trace.json',JSON.stringify(events.filter(e=>['TracingStartedInBrowser','process_name','process_labels','thread_name'].includes(e.name)||e.name.startsWith('sayzen-map:')),null,2)).then(()=>ws.close())}};
const call=(method,params={})=>new Promise(r=>{pending.set(++id,r);ws.send(JSON.stringify({id,method,params}))});
console.log(await call('Tracing.start',{categories:'devtools.timeline,disabled-by-default-devtools.timeline,blink.user_timing,__metadata',transferMode:'ReportEvents'}));
const targets=await(await fetch('http://127.0.0.1:9240/json')).json();
for(const t of targets.filter(t=>t.url.startsWith('https://sayzen.localhost/app/'))){const page=new WebSocket(t.webSocketDebuggerUrl);await new Promise(r=>page.onopen=r);await new Promise(r=>{page.onmessage=e=>{if(JSON.parse(e.data).id===1)r()};page.send(JSON.stringify({id:1,method:'Runtime.evaluate',params:{expression:"performance.mark('sayzen-map:'+location.pathname)"}}))});page.close()}
await new Promise(r=>setTimeout(r,250));console.log(await call('Tracing.end'));
