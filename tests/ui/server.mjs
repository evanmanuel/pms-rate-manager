// Local stand-in for Supabase (auth + REST + the admin-users function). Localhost only, throwaway data.
import http from 'node:http'; import fs from 'node:fs'; import pg from 'pg'; import crypto from 'node:crypto';
const PORT=8787, REPO='/home/claude/pms-rate-manager', DB=process.argv[2];
const pool=new pg.Pool({host:'/tmp',port:5499,user:'postgres',database:DB,max:5});
for (const o of [1082,1114,1184]) pg.types.setTypeParser(o, v=>o===1184?new Date(v).toISOString():v); pg.types.setTypeParser(20,Number); pg.types.setTypeParser(1700,Number);
const pw=new Map(), tok=new Map();              // email -> password, token -> {id,email}
const SERVICE='service-key';
const q=(s,a)=>pool.query(s,a).then(r=>r.rows);
const jwt=u=>{const e=o=>Buffer.from(JSON.stringify(o)).toString('base64url');const t=`${e({alg:'HS256',typ:'JWT'})}.${e({sub:u.id,email:u.email,role:'authenticated',exp:Math.floor(Date.now()/1e3)+86400})}.${crypto.randomBytes(16).toString('base64url')}`;tok.set(t,u);return t;};
const U=u=>({id:u.id,aud:'authenticated',role:'authenticated',email:u.email,app_metadata:{},user_metadata:{},created_at:new Date().toISOString()});
const id=x=>'"'+x.replace(/"/g,'')+'"';
async function rest(req,url,body){
  const t=(req.headers.authorization||'').replace('Bearer ',''), svc=t===SERVICE, u=tok.get(t);
  const role=svc?'service_role':u?'authenticated':'anon', c=await pool.connect();
  try{ await c.query('begin');
    await c.query("select set_config('request.jwt.claims',$1,true),set_config('request.headers',$2,true)",[JSON.stringify(u?{sub:u.id,email:u.email,role}:{role}),JSON.stringify(req.headers)]);
    await c.query('set local role '+role);
    const path=url.pathname.replace('/rest/v1/',''), pref=req.headers.prefer||'', single=(req.headers.accept||'').includes('pgrst.object'); let rows, count;
    if(path.startsWith('rpc/')){ const k=Object.keys(body||{}); const fn=path.slice(4);
      const srf=(await c.query('select proretset s from pg_proc where proname=$1',[fn])).rows[0];
      const r=(await c.query(`select * from ${id(fn)}(${k.map((x,i)=>id(x)+' => $'+(i+1)).join(',')})`,k.map(x=>body[x]))).rows;
      await c.query('commit'); return [200, srf?.s? r : (r[0]?Object.values(r[0])[0]:null)]; }
    const args=[], w=[], P=v=>{args.push(v);return '$'+args.length}; let order='',limit='',sel='*',conf='';
    for(const [k,v] of url.searchParams){
      if(k==='select'){sel=v.split(',').map(s=>s.trim()==='*'?'*':id(s.trim())).join(',');continue}
      if(k==='order'){order=' order by '+v.split(',').map(s=>{const[a,d]=s.split('.');return id(a)+(d==='desc'?' desc':'')}).join(',');continue}
      if(k==='limit'){limit=' limit '+Number(v);continue} if(k==='offset'||k==='columns')continue; if(k==='on_conflict'){conf=v;continue}
      const i=v.indexOf('.'),op=v.slice(0,i),val=v.slice(i+1);
      if(op==='in'){const L=[...val.slice(1,-1).matchAll(/"([^"]*)"|([^,]+)/g)].map(m=>m[1]??m[2]);w.push(L.length?`${id(k)}::text in (${L.map(P).join(',')})`:'false');}
      else if(v==='not.is.null')w.push(`${id(k)} is not null`);
      else if(op==='is')w.push(`${id(k)} is ${val==='null'?'null':'not null'}`);
      else{const o={eq:'=',neq:'<>',lt:'<',lte:'<=',gt:'>',gte:'>=',like:'like',ilike:'ilike'}[op]; if(!o)throw new Error('shim: op '+op); w.push(`${id(k)} ${o} ${P(o.includes('like')?val.replace(/\*/g,'%'):val)}`);} }
    const W=w.length?' where '+w.join(' and '):'', T=id(path);
    const ret=pref.includes('return=representation')?` returning ${sel}`:'';
    if(req.method==='GET'||req.method==='HEAD'){ if(pref.includes('count=exact'))count=(await c.query(`select count(*)::int n from ${T}${W}`,args)).rows[0].n; rows=(await c.query(`select ${sel} from ${T}${W}${order}${limit}`,args)).rows; }
    else if(req.method==='POST'){ rows=[]; for(const b of [].concat(body)){ const a=[],k=Object.keys(b); let up=''; if(pref.includes('merge-duplicates')){const pk=conf?conf.split(','):(await c.query("select attname from pg_index i join pg_attribute a on a.attrelid=i.indrelid and a.attnum=any(i.indkey) where indisprimary and indrelid=$1::regclass",[path])).rows.map(r=>r.attname); up=` on conflict (${pk.map(id)}) do update set ${k.map(x=>`${id(x)}=excluded.${id(x)}`)}`;}
        rows.push(...(await c.query(`insert into ${T} (${k.map(id)}) values (${k.map(x=>{a.push(b[x]!==null&&typeof b[x]==='object'?JSON.stringify(b[x]):b[x]);return '$'+a.length})})${up}${ret}`,a)).rows);} }
    else if(req.method==='PATCH'){ const k=Object.keys(body); rows=(await c.query(`update ${T} set ${k.map(x=>`${id(x)}=${P(body[x])}`)}${W}${ret}`,args)).rows; }
    else if(req.method==='DELETE') rows=(await c.query(`delete from ${T}${W}${ret}`,args)).rows;
    await c.query('commit');
    if(single){ if(rows.length!==1) return [406,{code:'PGRST116',message:'no single row',details:`The result contains ${rows.length} rows`}]; rows=rows[0]; }
    return [req.method==='POST'?201:200,rows,count!=null?{'content-range':`0-0/${count}`}:{}];
  }catch(e){await c.query('rollback').catch(()=>{});return [e.code==='42501'?403:400,{code:e.code||'X',message:e.message,details:null,hint:null}]}finally{c.release()} }
// Simulated Google: one separate Drive, mailbox and calendar per account; everything is logged with the account used
const G={}, acc=n=>G[n]??={files:new Map(),mail:[],cals:new Map(),n:0}; const realFetch=globalThis.fetch; let limited=3;
globalThis.fetch=async(u,o={})=>{ u=String(u?.url||u); if(!/googleapis\.com/.test(u)) return realFetch(u,o);
  const J=(b,st=200)=>new Response(st===204?null:JSON.stringify(b),{status:st}); const url=new URL(u), h=new Headers(o.headers);
  if(url.pathname==='/token'){const b=new URLSearchParams(o.body); if(b.get('code')){const[n,x]=b.get('code').split('|');return J({access_token:'at:'+n,refresh_token:'rt:'+n,scope:x==='partial'?'openid':'openid email https://www.googleapis.com/auth/drive.file https://www.googleapis.com/auth/gmail.send https://www.googleapis.com/auth/calendar.app.created'});} return J({access_token:'at:'+b.get('refresh_token').slice(3)});}
  if(url.pathname==='/revoke')return J({}); const n=(h.get('authorization')||'').replace('Bearer at:',''); if(!n)return J({error:{message:'no auth'}},401); const a=acc(n);
  if(url.pathname.includes('userinfo'))return J({email:n});
  if(url.pathname.includes('/messages/send')){a.mail.push(Buffer.from(JSON.parse(o.body).raw,'base64url').toString());return J({id:'m'});}
  if(url.pathname.startsWith('/upload/')){const t=await new Response(o.body).text(); const m=JSON.parse(t.match(/\r\n\r\n(\{.*?\})\r\n/s)[1]); const id=n+'-f'+(++a.n); a.files.set(id,{...m,content:t}); return J({id,name:m.name,mimeType:'x',size:9});}
  if(url.pathname.startsWith('/drive/v3/files')){const id=url.pathname.split('/')[4]; if(!id){const id2=n+'-d'+(++a.n);a.files.set(id2,JSON.parse(o.body));return J({id:id2});} const f=a.files.get(id); if(!f)return J({},404); if(o.method==='PATCH')Object.assign(f,JSON.parse(o.body)); return url.searchParams.get('alt')?new Response('filebytes'):J({id,trashed:!!f.trashed,name:f.name});}
  if(url.pathname.startsWith('/calendar/v3/')){const [, , ,,cal,,ev]=url.pathname.split('/').map(decodeURIComponent); if(ev&&limited-->0)return J({error:{errors:[{reason:'rateLimitExceeded'}],message:'Rate Limit Exceeded'}},403);
    if(!cal){const id=n+'-cal'+(++a.n);a.cals.set(id,{...JSON.parse(o.body),events:new Map()});return J({id});} const c=a.cals.get(cal); if(!c)return J({},404); const isEv=url.pathname.includes('/events');
    if(!isEv)return J({id:cal}); if(!ev){if(o.method==='POST'){const b=JSON.parse(o.body);c.events.set(b.id,b);return J(b);} return J({items:[...c.events.keys()].map(id=>({id}))});}
    if(o.method==='DELETE'){return c.events.delete(ev)?J({},204):J({},410);} if(!c.events.has(ev))return J({},404); c.events.set(ev,JSON.parse(o.body)); return J({});}
  return J({error:{message:'sim: '+u}},500); };
// the real edge function, run unchanged except its import line and Deno globals
let fn; globalThis.Deno={env:{get:k=>({SUPABASE_URL:`http://localhost:${PORT}`,SUPABASE_SERVICE_ROLE_KEY:SERVICE,GOOGLE_CLIENT_ID:'cid',GOOGLE_CLIENT_SECRET:'sec'})[k]},serve:h=>{fn=h}};
fs.writeFileSync('/home/claude/dev/fn.ts',fs.readFileSync(REPO+'/supabase/functions/admin-users/index.ts','utf8').replace('npm:@supabase/supabase-js@2','@supabase/supabase-js')); await import('./fn.ts'); const teamFn=fn;
fs.writeFileSync('/home/claude/dev/gfn.ts',fs.readFileSync(REPO+'/supabase/functions/google/index.ts','utf8').replace('npm:@supabase/supabase-js@2','@supabase/supabase-js').replace('npm:xlsx@0.18.5','xlsx')); await import('./gfn.ts'); const googleFn=fn; const files=new Map();
http.createServer(async(req,res)=>{ const url=new URL(req.url,'http://localhost'); const ch=[]; for await(const d of req)ch.push(d); const buf=Buffer.concat(ch), raw=buf.toString(); let body; try{body=raw?JSON.parse(raw):undefined}catch{}
  const H={'access-control-allow-origin':'*','access-control-allow-headers':req.headers['access-control-request-headers']||'*','access-control-allow-methods':'*','access-control-expose-headers':'*'};
  const send=(s,b,h={})=>{res.writeHead(s,{...H,'content-type':'application/json',...h});res.end(req.method==='HEAD'?'':b===undefined?'':JSON.stringify(b))};
  if(req.method==='OPTIONS'){res.writeHead(204,H);return res.end()}
  const p=url.pathname, bearer=(req.headers.authorization||'').replace('Bearer ','');
  try{
  if(p==='/auth/v1/token'){const [u]=await q('select id,email from auth.users where lower(email)=lower($1)',[body.email]); if(!u||pw.get(u.email)!==body.password)return send(400,{error_code:'invalid_credentials',msg:'Invalid login credentials'}); await q('update auth.users set last_sign_in_at=now() where id=$1',[u.id]); return send(200,{access_token:jwt(u),token_type:'bearer',expires_in:86400,expires_at:Math.floor(Date.now()/1e3)+86400,refresh_token:'r',user:U(u)});}
  if(p==='/auth/v1/user'&&req.method==='PUT'){const u=tok.get(bearer);if(!u)return send(401,{msg:'x'});pw.set(u.email,body.password);return send(200,U(u));}
  if(p==='/auth/v1/user'){const u=tok.get(bearer);const alive=u&&(await q('select 1 from auth.users where id=$1',[u.id])).length;return alive?send(200,U(u)):send(401,{msg:'bad token'});}
  if(p==='/auth/v1/logout'){tok.delete(bearer);return send(204)}
  if(p.startsWith('/auth/v1/admin/users')){ if(bearer!==SERVICE)return send(403,{msg:'no'}); const uid=p.split('/')[5];
    if(req.method==='POST'){const u={id:crypto.randomUUID(),email:body.email};await q('insert into auth.users(id,email) values($1,$2)',[u.id,u.email]);pw.set(u.email,body.password);return send(200,U(u));}
    const [u]=await q('select id,email from auth.users where id=$1',[uid]); if(!u)return send(404,{msg:'User not found'});
    if(req.method==='GET')return send(200,U(u)); if(req.method==='PUT'){pw.set(u.email,body.password);return send(200,U(u));} if(req.method==='DELETE'){await q('delete from auth.users where id=$1',[uid]);return send(200,{});} }
  if(p==='/functions/v1/admin-users'){const r=await teamFn(new Request('http://x/',{method:'POST',headers:{Authorization:req.headers.authorization||''},body:raw}));return send(r.status,await r.json());}
  if(p==='/__google'){return send(200,Object.fromEntries(Object.entries(G).map(([k,a])=>[k,{files:[...a.files.values()],mail:a.mail,cals:[...a.cals.values()].map(c=>({name:c.summary,tz:c.timeZone,events:[...c.events.values()]}))}])));}
  if(p==='/functions/v1/google'&&req.method==='GET'){const r=await googleFn(new Request('http://x'+req.url));return send(200,{to:r.headers.get('location')});}
  if(p==='/functions/v1/google'){const r=await googleFn(new Request('http://x/',{method:'POST',headers:{Authorization:req.headers.authorization||'','content-type':req.headers['content-type']||'',...(req.headers['x-cal-sync']?{'x-cal-sync':req.headers['x-cal-sync']}:{})},body:buf}));return send(r.status,await r.json().catch(()=>({})));}
  if(p.startsWith('/storage/v1/object/public/')){const f=files.get(decodeURIComponent(p.split('/public/')[1]));if(!f)return send(404,{});res.writeHead(200,{...H,'content-type':'image/png'});return res.end(f);}
  if(p.startsWith('/storage/v1/object/')){const u=tok.get(bearer),key=decodeURIComponent(p.split('/object/')[1]),c=await pool.connect(); try{await c.query('begin');await c.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify({sub:u?.id,role:u?'authenticated':'anon'})]);await c.query('set local role '+(bearer===SERVICE?'postgres':u?'authenticated':'anon'));
    if(req.method==='POST'&&key.startsWith('list/')){await c.query('commit');const pre=key.slice(key.indexOf('/')+1)+'/'+body.prefix+'/';return send(200,[...files.keys()].filter(k=>k.startsWith(pre)).map(k=>({name:k.slice(pre.length)})));}
    if(req.method==='POST'){const a=buf.indexOf(Buffer.from([0x89,0x50,0x4e,0x47])),z=buf.indexOf('IEND');if(a<0)throw new Error('mime type not supported');await c.query('insert into storage.objects(bucket_id,name) values($1,$2)',[key.split('/')[0],key.slice(key.indexOf('/')+1)]);files.set(key,buf.subarray(a,z+8));await c.query('commit');return send(200,{Key:key,Id:'x'});}
    if(req.method==='DELETE'){for(const x of body.prefixes){const d=await c.query('delete from storage.objects where bucket_id=$1 and name=$2',[key,x]);if(d.rowCount)files.delete(key+'/'+x);}await c.query('commit');return send(200,[]);}
  }catch(e){await c.query('rollback');return send(400,{statusCode:'403',error:'Unauthorized',message:e.message})}finally{c.release()}}
  if(p.startsWith('/rest/v1/')){const[s,b,h]=await rest(req,url,body);return send(s,b,h);}
  if(p==='/__seed'){pw.set(body.email,body.password);return send(200,{});}
  if(p.endsWith('/')||p.endsWith('.html')){res.writeHead(200,{'content-type':'text/html'});return res.end(fs.readFileSync(REPO+'/index.html','utf8').replace(/https:\/\/tbbfjvchtuchrahikwdp\.supabase\.co/,`http://localhost:${PORT}`));}
  send(404,{});
  }catch(e){send(500,{message:e.message})}
}).listen(PORT,'127.0.0.1',()=>console.log('up'));
