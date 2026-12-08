import fs from 'node:fs/promises';
const targets=await(await fetch('http://127.0.0.1:19339/json')).json();
const ws=new WebSocket(targets.find(t=>t.url.endsWith('/index.html')).webSocketDebuggerUrl);
await new Promise(r=>ws.onopen=r);
ws.onmessage=e=>{let x=JSON.parse(e.data);if(x.id===1){console.log(JSON.stringify(x));ws.close()}};
ws.send(JSON.stringify({id:1,method:'Runtime.evaluate',params:{expression:process.argv[2],returnByValue:true,awaitPromise:true}}));
