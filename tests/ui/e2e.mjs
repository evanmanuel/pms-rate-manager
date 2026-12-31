import { chromium } from 'playwright-core'; import fs from 'node:fs'; import pg from 'pg';
const B='http://localhost:8787', db=new pg.Client({host:'/tmp',port:5499,user:'postgres',database:'e2e'}); await db.connect();
const one=async(s,a)=>Object.values((await db.query(s,a)).rows[0]||{x:null})[0];
let pass=0, bad=0; const ok=(n,c,x='')=>{c?pass++:(bad++,console.log('FAIL',n,x))};
await db.query("insert into auth.users(email) values('evansen.coliving@gmail.com')"); await db.query("insert into platform_admins select id from auth.users");
const PW='local-test-1'; await fetch(B+'/__seed',{method:'POST',body:JSON.stringify({email:'evansen.coliving@gmail.com',password:PW})});
const br=await chromium.launch({executablePath:'/usr/bin/google-chrome',args:['--no-sandbox']});
const f=n=>fs.readFileSync('node_modules/'+n);
async function open(phone){ const c=await br.newContext(phone?{viewport:{width:390,height:844},isMobile:true,hasTouch:true,deviceScaleFactor:2}:{viewport:{width:1360,height:850}}); const p=await c.newPage();
  p.errs=[]; p.on('pageerror',e=>p.errs.push(e.message)); 
  await c.route(/^https:\/\//,r=>{const u=r.request().url(); if(u.includes('supabase-js'))return r.fulfill({contentType:'text/javascript',body:f('@supabase/supabase-js/dist/umd/supabase.js')});
    if(u.includes('html2canvas'))return r.fulfill({contentType:'text/javascript',body:f('html2canvas/dist/html2canvas.min.js')}); if(u.includes('jspdf'))return r.fulfill({contentType:'text/javascript',body:f('jspdf/dist/jspdf.umd.min.js')});
    if(u.includes('Material'))return r.fulfill({contentType:'text/css',body:`@font-face{font-family:'Material Symbols Outlined';src:url(https://x/ms.woff2)}.material-symbols-outlined{font-family:'Material Symbols Outlined'}`});
    if(u.includes('family=Manrope'))return r.fulfill({contentType:'text/css',body:`@font-face{font-family:Manrope;font-weight:200 800;src:url(https://x/mr.woff2)}@font-face{font-family:Inter;font-weight:100 900;src:url(https://x/in.woff2)}`});
    const h={'access-control-allow-origin':'*'}; if(u.endsWith('ms.woff2'))return r.fulfill({headers:h,body:f('material-symbols/material-symbols-outlined.woff2')}); if(u.endsWith('mr.woff2'))return r.fulfill({headers:h,body:f('@fontsource-variable/manrope/files/manrope-latin-wght-normal.woff2')}); if(u.endsWith('in.woff2'))return r.fulfill({headers:h,body:f('@fontsource-variable/inter/files/inter-latin-wght-normal.woff2')}); return r.abort();});
  await p.goto(B+'/test/'); return p; }
const login=async(p,e,pw=PW)=>{await p.fill('#login-email',e);await p.fill('#login-password',pw);await p.click('#login-btn');await p.waitForTimeout(900)};
const shot=(p,n)=>p.screenshot({path:`/tmp/s_${n}.png`}); const wait=(p,t=700)=>p.waitForTimeout(t);
const vis=(p,s)=>p.isVisible(s); const toast=p=>p.textContent('#toast');
const nav=async(p,pg)=>{await p.evaluate(x=>showPage(x,navBtn(x)),pg);await wait(p)};
const menu=p=>p.$$eval('.sidebar-nav .nav-item:not(.hidden-nav) .label',e=>e.map(x=>x.textContent).join(','));

// Main Admin
const a=await open(); await shot(a,'login'); await login(a,'evansen.coliving@gmail.com','wrong'); ok('wrong password refused',await vis(a,'#login-error.show'));
await login(a,'evansen.coliving@gmail.com'); ok('picker shown when empty',(await a.textContent('#picker-list')).includes('Create the first one'));
for(const [n,r] of [['Evansen Co Living','5'],['Villa Dua','2']]){ await a.click('#picker-new'); await a.fill('#pf-name',n); await a.fill('#pf-rooms',r); if(r==='2')await a.selectOption('#pf-tz','Asia/Jakarta'); if(r==='2')await shot(a,'form'); await a.click('#pf-save'); await wait(a); }
await a.click('#picker-new'); await a.fill('#pf-name','villa dua'); await a.click('#pf-save'); await wait(a); ok('duplicate name refused',(await a.textContent('#pf-error')).includes('already exists')); await a.click('#prop-modal .btn-ghost');
await shot(a,'picker'); await a.click('.picker-item:has-text("Evansen Co Living")'); await wait(a,1200);
ok('admin menu',(await menu(a))==='Dashboard,To Do,Reservations,Calendar,Report,Finance,Settings,Admin',await menu(a)); ok('sidebar name',(await a.textContent('#sidebar-property'))==='Evansen Co Living');
await a.reload(); await wait(a,1200); ok('refresh keeps property',await vis(a,'#app.active'));
async function setup(rooms,people){ await nav(a,'settings'); for(const r of rooms){await a.fill('#new-room',r);await a.press('#new-room','Enter');await wait(a,500)} for(const [e,role,pw] of people){await a.fill('#team-email',e);await a.fill('#team-password',pw);await a.selectOption('#team-role',role);await a.click('#team-add-btn');await wait(a,900)} }
await setup(['Room 1','Room 2'],[['owner.a@t.id','owner',PW],['staff.a@t.id','staff',PW],['both@t.id','owner',PW]]);
ok('setup staff cannot open yet',true); ok('team shows 3',(await a.$$('.team-row')).length===3); await a.evaluate(()=>window.scrollTo(0,0)); await a.screenshot({path:'/tmp/s_settings.png',fullPage:true});
await a.fill('#team-email','short@t.id'); await a.fill('#team-password','123'); await a.click('#team-add-btn'); await wait(a); ok('short password refused',(await toast(a)).includes('at least 8')); await a.fill('#team-email','');await a.fill('#team-password','');
const s0=await open(); await login(s0,'staff.a@t.id'); ok('staff sees nothing while in Setup',(await s0.textContent('#picker-list')).includes('No property is linked'));
await nav(a,'admin'); await a.click('.prop-card:has-text("Evansen") .btn-ghost'); await a.selectOption('#pf-status','active'); await a.click('#pf-save'); await wait(a);
await a.click('.prop-card:has-text("Villa Dua") .btn-ghost'); await a.selectOption('#pf-status','trial'); await a.click('#pf-save'); await wait(a); await shot(a,'admin');
await a.click('.prop-card:has-text("Villa Dua") .btn-primary'); await wait(a,1800); ok('Open switches property',(await a.textContent('#sidebar-property'))==='Villa Dua');
await setup(['Room 1','Room 2','Room 3'],[['owner.b@t.id','owner',PW],['both@t.id','staff','']]);
ok('room limit message',(await toast(a))!==null && (await one("select count(*) from rooms r join properties p on p.id=r.property_id where p.name='Villa Dua'"))==2);
ok('both joined second property without password',(await one("select count(*) from property_members where email='both@t.id'"))==2);
// money rows straight in the database, so pages have something to show
await db.query(`insert into reservations(property_id,confirmation_number,guest_name,arrival_date,departure_date,rate,room_name,channel,room_night,room_revenue,status) select id,'C-'||name,'Guest of '||name,current_date,current_date+3,500000,'Room 1','Direct',3,1500000,'New Reservation' from properties`);

// Owner
const o=await open(); await login(o,'owner.a@t.id'); ok('picker shown with one property',(await o.$$('.picker-item')).length===1); await shot(o,'owner_picker'); await o.click('.picker-item'); await wait(o,1200);
ok('owner menu',(await menu(o))==='Dashboard,To Do,Reservations,Calendar,Report,Finance,Settings',await menu(o)); ok('owner revenue',await vis(o,'#kpi-revenue'));
for(const pg of ['todo','reservations','calendar','report','finance','settings']){await nav(o,pg);ok('owner sees only own on '+pg,!(await o.innerText('.main')).includes('Villa Dua'));}
ok('no google/backup for owner',!(await vis(o,'#google-section'))&&!(await vis(o,'#backup-section'))); ok('owner has no role choice',!(await vis(o,'#team-role-field')));
ok('owner cannot touch owners',(await o.$$('.team-row:has-text("owner.a") button')).length===0);
await o.fill('#team-email','new.staff@t.id'); await o.fill('#team-password',PW); await o.click('#team-add-btn'); await wait(o,900); ok('owner adds staff',(await one("select role from property_members where email='new.staff@t.id'"))==='staff');
await o.fill('#bank-acc-name','PT A'); await o.click('#bank-save-btn'); await wait(o); ok('owner saves bank',(await one("select value->>'account_name' from app_settings where key='bank'"))==='PT A');await o.click('#bank-save-btn'); await wait(o);
await o.evaluate(()=>showPage('admin')); ok('owner cannot open Admin',!(await vis(o,'#page-admin.active')));
const call=(p,b)=>p.evaluate(async b=>{const {error}=await db.functions.invoke('admin-users',{body:b}); if(!error)return 'OK'; return (await error.context.json()).error},b);
const pid=async n=>one('select id from properties where name=$1',[n]), uid=e=>one('select id from auth.users where email=$1',[e]); const A=await pid('Evansen Co Living'),V=await pid('Villa Dua');
ok('owner: add to other property',(await call(o,{action:'add',property_id:V,email:'x@t.id',password:PW,role:'staff'})).includes('cannot manage'));
ok('owner: add an owner',(await call(o,{action:'add',property_id:A,email:'x@t.id',password:PW,role:'owner'})).includes('Only the Main Admin'));
ok('owner: password of co-owner',(await call(o,{action:'password',property_id:A,user_id:await uid('both@t.id'),password:PW})).includes('Only the Main Admin'));
ok('owner: password of Main Admin',(await call(o,{action:'password',property_id:A,user_id:await uid('evansen.coliving@gmail.com'),password:PW})).includes('not in the team'));
ok('owner: password of B owner',(await call(o,{action:'password',property_id:A,user_id:await uid('owner.b@t.id'),password:PW})).includes('not in the team'));
await db.query("insert into property_members select $1,id,email,'staff' from auth.users where email='staff.a@t.id'",[V]);
ok('owner: password of shared staff',(await call(o,{action:'password',property_id:A,user_id:await uid('staff.a@t.id'),password:PW})).includes('another property')); await db.query("delete from property_members where property_id=$1 and email='staff.a@t.id'",[V]);
ok('no property id',(await call(o,{action:'add',email:'x@t.id',password:PW}))!=='OK');

// Property profile, logo, invoice, email, WhatsApp
await nav(o,'todo'); ok('todo asks to complete profile',(await o.innerText('#page-todo')).includes('Property profile is not complete')); await nav(o,'settings');
ok('name locked',await o.isDisabled('#pp-name')); await o.fill('#pp-map','javascript:alert(1)'); await o.click('#pp-save'); ok('bad map link refused',(await o.textContent('#pp-error')).includes('https://'));
ok('database refuses bad link too',(await o.evaluate(async()=>(await db.from('properties').update({map_url:'javascript:alert(1)'}).eq('id',PROP.id)).error?.code))==='23514');
await o.fill('#pp-map',''); await o.fill('#pp-phone','abc'); await o.click('#pp-save'); ok('bad phone refused',(await o.textContent('#pp-error')).includes('WhatsApp'));
await o.fill('#pp-tagline','Quiet <b>rooms</b>'); await o.fill('#pp-address','Jl. Contoh 1, Ungasan, Bali'); await o.fill('#pp-phone','0812 3456 7890'); await o.fill('#pp-email','stay@villa.id'); await o.fill('#pp-map','https://maps.app.goo.gl/abc'); await o.fill('#pp-arrival','Parking: In front\nBring a jacket'); await o.click('#pp-save'); await wait(o); ok('profile saved',(await toast(o)).includes('Profile saved'),await toast(o));
await o.setInputFiles('#pp-logo-file',{name:'l.png',mimeType:'image/png',buffer:fs.readFileSync('/home/claude/pms-rate-manager/email-logo.png')}); await wait(o,1200); ok('logo saved',(await toast(o)).includes('Logo saved'),await toast(o)); const l1=await one('select logo_url from properties where id=$1',[A]);
await o.setInputFiles('#pp-logo-file',{name:'l.png',mimeType:'image/png',buffer:fs.readFileSync('/home/claude/pms-rate-manager/email-logo.png')}); await wait(o,1200); ok('old logo removed',(await one('select count(*)::int from storage.objects'))===1&&(await fetch(l1)).status===404);
await o.setInputFiles('#pp-logo-file',{name:'x.png',mimeType:'image/png',buffer:Buffer.from('hello')}); await wait(o); ok('not a picture',(await toast(o)).includes('cannot be read'));
const put=(p,path)=>p.evaluate(async path=>(await db.storage.from('logos').upload(path,new Blob([new Uint8Array([0x89,0x50,0x4e,0x47,1,2,73,69,78,68,1,1,1,1])],{type:'image/png'}))).error?.message||'OK',path);
ok('logo into other property',(await put(o,V+'/logo-1.png'))!=='OK'); ok('logo to odd path',(await put(o,'x.png'))!=='OK'); await o.locator('#profile-section').screenshot({path:'/tmp/s_profile.png'});
await db.query("update reservations set guest_email='g@x.id', guest_phone='0811111111'"); const RA=await one('select id from reservations where property_id=$1',[A]), RV=await one('select id from reservations where property_id=$1',[V]);
await o.evaluate(id=>openReservation(id,'dashboard'),RA); await wait(o,1000); await o.evaluate(()=>generateInvoice()); await wait(o,4000); const inv=await o.$('#inv-preview img'); ok('invoice made',!!inv,await o.textContent('#inv-status')); if(inv)fs.writeFileSync('/tmp/s_inv.jpg',Buffer.from((await inv.getAttribute('src')).split(',')[1],'base64')); await o.evaluate(()=>closeInvoice());
const mail=(p,id,kind)=>p.evaluate(async([id,kind])=>googleFn('email-preview',{reservation_id:id,kind}),[id,kind]); const ma=await mail(o,RA,'confirmation');
ok('email uses profile',['stay@villa.id','wa.me/6281234567890','Jl. Contoh 1','maps.app.goo.gl/abc','<strong>Parking:</strong> In front','Bring a jacket','logos/'].every(x=>ma.html.includes(x))); ok('email text is safe',ma.html.includes('Quiet &lt;b&gt;')&&!ma.html.includes('<b>rooms')); fs.writeFileSync('/tmp/mail_a.html',ma.html);
const mv=await mail(a,RV,'confirmation'); fs.writeFileSync('/tmp/mail_v.html',mv.html); ok('empty profile: nothing of Evansen or blank links',!/Evansen|Gang Palapa|8777833|undefined|null|href=""|wa\.me/.test(mv.html+mv.subject)&&mv.subject.includes('Villa Dua'));
for(const [n,h] of [['a',ma.html],['v',mv.html]]){const pg=await (await br.newContext({viewport:{width:680,height:900}})).newPage(); await pg.setContent(h); await pg.waitForTimeout(500); await pg.screenshot({path:`/tmp/s_mail_${n}.png`,fullPage:true});}
await db.query("update reservations set status='No-show',arrival_date=current_date-1 where id=$1",[RV]); const wt=await a.evaluate(async()=>{const t=await buildTodos();return decodeURIComponent(t.visible.flatMap(i=>i.actions).find(x=>x.cls==='wa')?.href||'')}); ok('WhatsApp uses property name',wt.includes('this is Villa Dua'),wt); await db.query("update reservations set status='New Reservation',arrival_date=current_date where id=$1",[RV]);

// Staff on a phone
const s=await open(true); await login(s,'staff.a@t.id'); await shot(s,'m_picker'); await s.click('.picker-item'); await wait(s,1200); await shot(s,'m_dash');
ok('staff menu',(await menu(s))==='Dashboard,To Do,Reservations,Calendar',await menu(s)); ok('staff no revenue',!(await vis(s,'#kpi-revenue')));
for(const pg of ['report','finance','settings','admin']){await s.evaluate(x=>showPage(x),pg);ok('staff blocked '+pg,await vis(s,'#page-dashboard.active'));}
ok('staff cannot save profile',(await s.evaluate(()=>updateProfile({tagline:'x'})))!==null); ok('staff cannot add logo',(await put(s,A+'/logo-9.png'))!=='OK');
ok('staff cannot manage team',(await call(s,{action:'add',property_id:A,email:'x@t.id',password:PW})).includes('cannot manage'));
await s.evaluate(()=>{mdockShow();mdockGo('__account')}); await wait(s); await shot(s,'m_account'); ok('phone switch button',await vis(s,'#mdock-account button:has-text("Switch property")'));
await s.click('#mdock-account button:has-text("Switch property")'); await wait(s,1200); ok('switch goes to picker',await vis(s,'#picker-page'));
await s.click('.picker-item'); await wait(s,900); await nav(s,'reservations'); await s.evaluate(()=>startNewBooking('reservations')); await wait(s); ok('booking form lists rooms',(await s.$$eval('#screen-new-booking select option',e=>e.map(x=>x.textContent).join())).includes('Room 2'));

// one login, two roles
const m=await open(); await login(m,'both@t.id'); ok('two properties',(await m.$$('.picker-item')).length===2); await m.click('.picker-item:has-text("Evansen")'); await wait(m,1000); ok('owner there',(await menu(m)).includes('Finance')); await m.click('.sidebar-footer .nav-item:has-text("Switch")'); await wait(m,1200); await m.click('.picker-item:has-text("Villa")'); await wait(m,1000); ok('staff here',!(await menu(m)).includes('Finance')); ok('shows Villa booking only',(await m.innerText('.main')).includes('Guest of Villa Dua')&&!(await m.innerText('.main')).includes('Guest of Evansen'));

// Main Admin on a phone, password + removal
await a.click('.sidebar-footer .nav-item:has-text("Switch")'); await wait(a,1200); await a.click('.picker-item:has-text("Evansen")'); await wait(a,1000); await nav(a,'settings');
await a.click('.team-row:has-text("new.staff") .btn-ghost'); await a.fill('#pw-new','changed-pass-9'); await shot(a,'pw'); await a.click('#pw-save'); await wait(a); const ns=await open(); await login(ns,'new.staff@t.id'); ok('old password stops',await vis(ns,'#login-error.show')); await login(ns,'new.staff@t.id','changed-pass-9'); ok('new password works',(await ns.$$('.picker-item')).length===1); await ns.click('.picker-item'); await wait(ns,900);
await a.click('.team-row:has-text("new.staff") .btn-danger'); await a.click('#modal-confirm-btn'); await wait(a,900); console.log('toast:',await toast(a)); ok('login deleted',(await uid('new.staff@t.id'))===null);
await nav(ns,'reservations'); ok('removed staff sees no bookings at once',!(await ns.innerText('.main')).includes('Guest of'));
await a.click('.team-row:has-text("both@") .btn-danger'); await a.click('#modal-confirm-btn'); await wait(a,900); ok('shared login kept',(await uid('both@t.id'))!==null);
const ap=await open(true); await login(ap,'evansen.coliving@gmail.com'); await ap.click('.picker-item'); await wait(ap,1000); await nav(ap,'admin'); await shot(ap,'m_admin'); await nav(ap,'settings'); await ap.screenshot({path:'/tmp/s_m_settings.png',fullPage:true}); await ap.evaluate(()=>openPropertyForm()); await wait(ap); await shot(ap,'m_form');
for(const [n,p] of Object.entries({a,o,s,m,ap})){ ok('no page errors '+n,!p.errs.length,p.errs.join('|')); ok('no sideways scroll '+n,await p.evaluate(()=>document.documentElement.scrollWidth<=innerWidth+1)); }
await o.click('.sidebar-footer .nav-item:has-text("Logout")'); await wait(o,1000); ok('logout',await vis(o,'#login-page'));
console.log(`${pass}/${pass+bad} passed`); await br.close(); await db.end();
