import fs from 'node:fs/promises';
const targets=await(await fetch('http://127.0.0.1:9240/json')).json();
async function connect(page){const ws=new WebSocket(targets.find(t=>t.url.endsWith('/'+page)).webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let i=0;const p=new Map();ws.onmessage=e=>{const x=JSON.parse(e.data);if(x.id){p.get(x.id)?.(x);p.delete(x.id)}};return {ws,ev:expression=>new Promise((r,reject)=>{p.set(++i,x=>x.error||x.result?.exceptionDetails?reject(Error(JSON.stringify(x))):r(x.result?.result?.value));ws.send(JSON.stringify({id:i,method:'Runtime.evaluate',params:{expression,awaitPromise:true,returnByValue:true}}))})}}
const main=await connect('index.html'),island=await connect('island.html'),pill=await connect('voice.html'),toast=await connect('toast.html');const rows={};
const delay=ms=>new Promise(r=>setTimeout(r,ms));
async function visible(page,selector,words=''){return page.ev(`new Promise(r=>{const start=performance.now();function tick(){const el=document.querySelector(${JSON.stringify(selector)});let visible=!!el&&el.getBoundingClientRect().width>10&&el.getBoundingClientRect().height>10&&el.innerText.includes(${JSON.stringify(words)});for(let node=el;visible&&node;node=node.parentElement){const s=getComputedStyle(node);visible=s.display!=='none'&&s.visibility!=='hidden'&&Number(s.opacity)>.01}if(visible)requestAnimationFrame(()=>r({ok:true,text:el.innerText}));else if(performance.now()-start>5000)r({ok:false,text:document.body.innerText});else requestAnimationFrame(tick)}requestAnimationFrame(tick)})`)}
try{
 for(const [name,page,command,selector,words] of [['pill',pill,'sayzen_preview_overlay','.sz-pill.on',''],['island',island,'sayzen_preview_notch','.sz-island-content','Your answers'],['toast',toast,'sayzen_preview_toast','.sz-toast','']]){
  rows[name]=[];
  for(let n=0;n<20;n++){
   await main.ev("window.sayzen.invoke('close_command_modal')");
   if(name==='toast'){await toast.ev("document.querySelector('.sz-toast')?.click()");await delay(300);await toast.ev("window.sayzen.invoke('hide_toast_overlay')")}
   await delay(350);const t=performance.now();await main.ev(`window.sayzen.invoke('${command}')`);const result=await visible(page,selector,words);if(!result.ok)throw Error(name+' '+JSON.stringify(result));rows[name].push(performance.now()-t);
  }
 }
 await toast.ev("document.querySelector('.sz-toast')?.click()");await main.ev("window.sayzen.invoke('close_command_modal')");await delay(350);
 let t=performance.now();await main.ev("window.sayzen.invoke('sayzen_preview_notice')");let result=await visible(island,'.sz-island-content','Performance notice');if(!result.ok)throw Error('notice '+JSON.stringify(result));rows.notice={milliseconds:performance.now()-t,...result};await main.ev("window.sayzen.invoke('close_command_modal')");await delay(500);
 t=performance.now();await main.ev("window.sayzen.invoke('sayzen_preview_approval')");result=await visible(island,'.sz-island-content','Performance approval');if(!result.ok)throw Error('approval '+JSON.stringify(result));rows.approval={milliseconds:performance.now()-t,...result};
 await fs.writeFile(process.argv[2],JSON.stringify({metric:'bridge request to visible DOM and next frame; not physical DWM presentation',rows},null,2));console.log(JSON.stringify(rows));
}finally{for(const page of [main,island,pill,toast])page.ws.close()}
