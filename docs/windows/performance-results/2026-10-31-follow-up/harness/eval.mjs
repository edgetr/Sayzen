import fs from 'node:fs/promises';
const targets=await(await fetch('http://127.0.0.1:9240/json')).json();
const target=targets.find(t=>t.url.endsWith('/'+(process.env.PAGE||'index.html')));
const ws=new WebSocket(target.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);
ws.onmessage=e=>{const x=JSON.parse(e.data);if(x.id===1){console.log(JSON.stringify(x));ws.close()}};
ws.send(JSON.stringify({id:1,method:'Runtime.evaluate',params:{expression:await fs.readFile(process.argv[2],'utf8'),awaitPromise:true,returnByValue:true}}));
