process.on('unhandledRejection',e=>{console.log(e.stack);process.exit(1)});
import fs from 'node:fs/promises';

async function connect(page){const targets=await(await fetch('http://127.0.0.1:9240/json')).json();const ws=new WebSocket(targets.find(t=>t.url.endsWith('/'+page)).webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let i=0;const p=new Map();ws.onmessage=e=>{const x=JSON.parse(e.data);if(x.id){p.get(x.id)?.(x);p.delete(x.id)}};return {ws,ev:expression=>new Promise((r,reject)=>{const timeout=setTimeout(()=>reject(Error("CDP timeout: "+expression)),10000);p.set(++i,x=>{clearTimeout(timeout);return x.error||x.result?.exceptionDetails?reject(Error(JSON.stringify(x))):r(x.result?.result?.value)});ws.send(JSON.stringify({id:i,method:'Runtime.evaluate',params:{expression,awaitPromise:true,returnByValue:true}}))})}}
const main=await connect('index.html'),island=await connect('island.html'),pill=await connect('voice.html');let toast;const rows={};
const delay=ms=>new Promise(r=>setTimeout(r,ms));
async function visibleOnce(page,selector,words=''){return page.ev(`new Promise(r=>{const start=performance.now();function tick(){const el=document.querySelector(${JSON.stringify(selector)});let visible=!!el&&el.getBoundingClientRect().width>10&&el.getBoundingClientRect().height>10&&el.innerText.includes(${JSON.stringify(words)});for(let node=el;visible&&node;node=node.parentElement){const s=getComputedStyle(node);visible=s.display!=='none'&&s.visibility!=='hidden'&&Number(s.opacity)>.01}if(visible)requestAnimationFrame(()=>r({ok:true,text:el.innerText}));else if(performance.now()-start>5000)r({ok:false,text:document.body.innerText});else requestAnimationFrame(tick)}requestAnimationFrame(tick)})`)}
async function visible(page,selector,words='') {const deadline=performance.now()+10000;for(;;){try{return await visibleOnce(page,selector,words)}catch(e){if(!e.message.includes('context was destroyed')||performance.now()>deadline)throw e;await delay(5)}}}

try{
 for(const [name,initialPage,command,selector,words] of [['pill',pill,'sayzen_preview_overlay','.sz-pill.on',''],['island',island,'sayzen_preview_notch','.sz-island-content','Your answers'],['toast',null,'sayzen_preview_toast','.sz-toast','']]){
  console.log(name);let page=initialPage;rows[name]=[];
  try{for(let n=0;n<5;n++){console.log(name,n);
   await main.ev("window.sayzen.invoke('close_command_modal')");
   if(name==='toast'&&toast){await toast.ev("document.querySelector('.sz-toast')?.click()");await delay(300);await toast.ev("void window.sayzen.invoke('hide_toast_overlay')")}
   await delay(350);const t=performance.now();await main.ev(`window.sayzen.invoke('${command}')`);if(name==='toast'&&!toast){for(let retry=0;retry<100;retry++){try{toast=await connect('toast.html');page=toast;break}catch{await delay(5)}}}const result=await visible(page,selector,words);if(!result.ok)throw Error(name+' '+JSON.stringify(result));rows[name].push(performance.now()-t);
  }
 }catch(e){rows[name+'Error']=e.message;console.log(e.message)}
 }
 await toast?.ev("document.querySelector('.sz-toast')?.click()");await main.ev("window.sayzen.invoke('close_command_modal')");await delay(350);
 rows.noticeRepeats=[];rows.approvalRepeats=[];for(let repeat=0;repeat<3;repeat++){let t=performance.now();await main.ev("window.sayzen.invoke('sayzen_preview_notice')");let result=await visible(island,'.sz-island-content','Performance notice');if(!result.ok)throw Error('notice '+JSON.stringify(result));rows.notice={milliseconds:performance.now()-t,...result};rows.noticeRepeats.push(rows.notice.milliseconds);await island.ev("(()=>{const b=[...document.querySelectorAll('button')].find(b=>b.innerText.trim().endsWith('Dismiss'));b?.click()})()");await delay(350);await main.ev("window.sayzen.invoke('close_command_modal')");await delay(500);
 t=performance.now();await main.ev("window.sayzen.invoke('sayzen_preview_approval')");result=await visible(island,'.sz-island-content','Performance approval');if(!result.ok)throw Error('approval '+JSON.stringify(result));rows.approval={milliseconds:performance.now()-t,...result};rows.approvalRepeats.push(rows.approval.milliseconds);await main.ev("window.sayzen.invoke('close_command_modal')");await delay(500);}
 await fs.writeFile(process.argv[2],JSON.stringify({metric:'bridge request to visible DOM and next frame; not physical DWM presentation',rows},null,2));console.log(JSON.stringify(rows));
}catch(e){console.log(e.stack);await fs.writeFile(process.argv[2]+'.failure.json',JSON.stringify({rows,error:e.stack},null,2));process.exitCode=1}finally{for(const page of [main,island,pill,toast])page?.ws.close()}
