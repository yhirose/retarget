// node render.mjs intro|howto|intro-ja|howto-ja still T1 T2 ...   -> stills/*.jpg
// node render.mjs intro|howto|intro-ja|howto-ja video OUT.mp4     -> the whole video, 30 fps, several Chromes at once
// node render.mjs intro|howto|intro-ja|howto-ja thumb OUT.jpg     -> the thumbnail for YouTube, 1280x720: the opening, once it is drawn
import {spawn,execFileSync} from 'node:child_process';import {mkdirSync,writeFileSync,rmSync,mkdtempSync} from 'node:fs';import {tmpdir} from 'node:os';import {join,dirname} from 'node:path';import {fileURLToPath} from 'node:url'
const dir=dirname(fileURLToPath(import.meta.url)),[kind,mode,...args]=process.argv.slice(2),FPS=30,TABS=3
// One Chrome per worker: tabs of one Chrome share a process and take turns.
const all=[]
async function browser(){const prof=mkdtempSync(join(tmpdir(),'rtv-'))
 const chrome=spawn('/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',['--headless=new','--remote-debugging-port=0','--allow-file-access-from-files','--no-first-run','--user-data-dir='+prof,'about:blank'],{stdio:['ignore','ignore','pipe']})
 all.push({chrome,prof})
 return new Promise((ok,no)=>{let b='';chrome.stderr.on('data',d=>{b+=d;const m=b.match(/ws:\/\/127\.0\.0\.1:(\d+)/);if(m)ok(m[1])});setTimeout(()=>no(new Error('Chrome did not start: '+b)),20000).unref()})}
async function tab(kind){const port=await browser();const j=await(await fetch(`http://127.0.0.1:${port}/json/new?${encodeURIComponent('file://'+dir+'/video.html#render-'+kind)}`,{method:'PUT'})).json();const ws=new WebSocket(j.webSocketDebuggerUrl);await new Promise(r=>ws.onopen=r);let id=0;const w=new Map
 ws.onmessage=m=>{const d=JSON.parse(m.data);w.get(d.id)?.(d);w.delete(d.id)}
 const ev=async x=>{const n=++id;const d=await new Promise(r=>{w.set(n,r);ws.send(JSON.stringify({id:n,method:'Runtime.evaluate',params:{expression:x,awaitPromise:true,returnByValue:true}}))});if(d.result?.exceptionDetails)throw new Error(JSON.stringify(d.result.exceptionDetails.exception?.description));return d.result.result.value}
 for(let i=0;i<100&&!await ev('typeof ready!=="undefined"');i++)await new Promise(r=>setTimeout(r,50))
 return{total:await ev('ready'),shot:async t=>Buffer.from(await ev(`draw(${t}),document.getElementById('c').toDataURL('image/jpeg',.95).slice(23)`),'base64'),ev,check:()=>ev('JSON.stringify({missing:[...MISSING],wide:[...new Set(WIDE)]})')}}
try{
 if(mode==='still'){const t=await tab(kind);mkdirSync(join(dir,'stills'),{recursive:true});console.log('total',t.total,'starts',await t.ev('T.join(" ")'));for(const a of args)writeFileSync(join(dir,'stills',`${String(a).padStart(6,'0')}.jpg`),await t.shot(+a));console.log(await t.check())}
 else if(mode==='thumb'){const t=await tab(kind);execFileSync('ffmpeg',['-y','-loglevel','error','-f','mjpeg','-i','-','-vf','scale=1280:720','-q:v','2','-frames:v','1','-update','1',args[0]],{input:await t.shot(await t.ev('T[1]-1')),stdio:['pipe','inherit','inherit']});console.log(await t.check())}
 else{const tabs=await Promise.all(Array.from({length:TABS},()=>tab(kind))),N=Math.round(tabs[0].total*FPS)
  const ff=spawn('ffmpeg',['-y','-loglevel','error','-f','image2pipe','-c:v','mjpeg','-framerate',FPS,'-i','-','-vf','scale=out_color_matrix=bt709:out_range=tv,format=yuv420p','-c:v','libx264','-preset','fast','-crf','17','-colorspace','bt709','-color_primaries','bt709','-color_trc','bt709','-movflags','+faststart',args[0]],{stdio:['pipe','inherit','inherit']})
  for(let i=0;i<N;i+=TABS){const b=await Promise.all(tabs.map((t,k)=>i+k<N?t.shot((i+k)/FPS):null));for(const x of b)if(x&&!ff.stdin.write(x))await new Promise(r=>ff.stdin.once('drain',r))}
  ff.stdin.end();const c=await new Promise(r=>ff.on('close',r));console.log('frames',N,'seconds',N/FPS,'ffmpeg',c);if(c)process.exitCode=1}
}finally{for(const{chrome,prof}of all){const gone=new Promise(r=>chrome.on('exit',r));chrome.kill();await gone;rmSync(prof,{recursive:true,force:true,maxRetries:5,retryDelay:200})}}
process.exit()
