import { endpoint, publicKey, enableCustomerSms } from './config.js';
const $=id=>document.getElementById(id);
const clock=new Intl.DateTimeFormat('ar-SY-u-nu-latn',{timeZone:'Asia/Damascus',dateStyle:'medium',timeStyle:'short'});
const money=n=>new Intl.NumberFormat('en').format(n)+' ل.س';
const statusNames={vacant:'فارغة',reserved:'محجوزة',occupied:'مليانة'};
const viewNames=['tables','matches','snacks','profile'];
let snapshot=null, lastSync=0, syncAnchor=null, inflight=false;
const make=(tag,label,cls)=>Object.assign(document.createElement(tag),{textContent:label??'',className:cls??''});
const screen=()=>location.hash.slice(1);
function nav(){const s=viewNames.includes(screen())?screen():'tables';for(const name of viewNames)$(name).hidden=name!==s;for(const link of document.querySelectorAll('.tabs a')){if(link.hash==='#'+s)link.setAttribute('aria-current','page');else link.removeAttribute('aria-current');}}
const timeVal=v=>v==null?NaN:typeof v==='number'?v:Date.parse(v);
const sessionNow=()=>syncAnchor?syncAnchor.server+performance.now()-syncAnchor.local:Date.now();
function duration(ms,up){const t=Math.max(0,up?Math.floor(ms/1000):Math.ceil(ms/1000));const fmt=n=>String(n).padStart(2,'0');return [Math.floor(t/3600),Math.floor(t%3600/60),t%60].map(fmt).join(':');}
function updateTimers(){
 const now=sessionNow();
 for(const el of document.querySelectorAll('[data-clock]')){
 const t=Number(el.dataset.clock),up=el.dataset.up==='true';el.textContent=duration(up?now-t:t-now,up);
 const g=el.closest('.gauge-box');
 if(g){
   const start=Number(el.dataset.start), fraction=up?100:Number.isFinite(start)&&t>start?Math.min(100,Math.max(0,100*(t-now)/(t-start))):(now<t?100:0);
   g.querySelector('.gauge-fill').setAttribute('stroke-dasharray',fraction+' 100');
   g.dataset.expired=String(!up&&now>=t);
 }
 if(!up&&now>=t)el.nextElementSibling.textContent='انتهى الوقت، بانتظار تأكيد الطاولة';
 }
}
function gauge(table,status){
 const g=make('div',null,'gauge-box'), ns='http://www.w3.org/2000/svg',svg=document.createElementNS(ns,'svg'),core=make('div',null,'gauge-core');
 svg.setAttribute('viewBox','0 0 160 160');svg.setAttribute('aria-hidden','true');
 for(const cls of ['gauge-track','gauge-fill']){
  const ring=document.createElementNS(ns,'circle');ring.setAttribute('class',cls);ring.setAttribute('cx','80');ring.setAttribute('cy','80');ring.setAttribute('r','74');ring.setAttribute('pathLength','100');svg.append(ring);
  if(cls==='gauge-fill')ring.setAttribute('stroke-dasharray',status==='vacant'?'100 100':status==='reserved'?'70 100':'0 100');
 }
 if(status==='occupied'){
  const end=timeVal(table.endsAt),start=timeVal(table.startedAt),up=table.endsAt==null;
  if(Number.isFinite(up?start:end)){
   const c=make('b',null,'clock timer-digits');c.dir='ltr';c.dataset.clock=up?start:end;c.dataset.up=up;if(Number.isFinite(start))c.dataset.start=start;
   core.append(c,make('span',up?'وقت مفتوح · المنقضي':'الوقت المتبقي','timer-caption'));
  }else core.append(make('strong','مليانة','timer-digits'),make('span','الوقت غير محدد','timer-caption'));
 }else core.append(make('strong',statusNames[status],'timer-digits'));
 g.append(svg,core);return g;
}
function empty(text){return make('p',text,'placeholder');}
function rows(value){return Array.isArray(value)?value:[];}
function tables(data){
 const totals={vacant:0,reserved:0,occupied:0};const nodes=[];
 for(const t of rows(data)){
  if(!Object.hasOwn(statusNames,t.status))continue;
  totals[t.status]++;
  const card=make('article',null,'card table-tile');card.dataset.console=t.console||'';
  const top=make('div',null,'table-top'), tag=make('span',statusNames[t.status],'tag');tag.dataset.state=t.status;
  top.append(make('h3',t.label||'طاولة '+t.id),tag);card.append(top);
  if(t.console)card.append(make('p',t.console==='CAFE'?'كافيه':t.console,'device'));
  card.append(gauge(t,t.status));
  nodes.push(card);
 }
 $('summary').replaceChildren(...Object.entries(totals).map(([k,n])=>{const el=make('span',statusNames[k]+' '+n,'tag');el.dataset.state=k;return el;}));
 $('table-list').replaceChildren(...(nodes.length?nodes:[empty('ما في طاولات منشورة حالياً.')]));
 updateTimers();
}
function matches(data){
 const nodes=rows(data).map(m=>{
  const card=make('article',null,'glass card event'), art=make('div','XO / MATCH','event-art'),body=make('div',null,'event-body');
  try{const u=new URL(m.imageUrl);if(u.protocol==='https:'&&!u.username&&!u.password){const img=make('img');img.alt='';img.loading='lazy';img.referrerPolicy='no-referrer';img.onerror=()=>{art.textContent='XO / MATCH';};img.src=u.href;art.replaceChildren(img);}}catch{}
  const at=timeVal(m.startsAt);
  body.append(make('p',[m.league,Number.isFinite(at)?clock.format(at)+' · توقيت دمشق':''].filter(Boolean).join(' • '),'event-meta'),make('h3',m.title||'مباراة'),make('p',m.description||''));
  const info=m.ticketsAvailable?(m.price!=null?money(m.price)+' • التذاكر متاحة':'التذاكر متاحة'):'التذاكر غير متاحة حالياً';
  body.append(make('p',info,'hint'),make('p','استفسر عن الحجز من كاشير XO. ما في دفع أو حجز أونلاين من هون.','small'));card.append(art,body);return card;
 });$('match-list').replaceChildren(...(nodes.length?nodes:[empty('ما في مباريات منشورة حالياً.')]));
}
function snacks(data){
 const groups=new Map();
 for(const s of rows(data)){const cat=s.category||'سناكات';if(!groups.has(cat))groups.set(cat,[]);groups.get(cat).push(s);}
 $('snack-list').replaceChildren(...(groups.size?[...groups].map(([cat,items])=>{const sec=make('section',null,'card'),ul=make('ul');for(const s of items){const li=make('li');li.append(make('span',s.name),make('strong',s.price==null?'السعر غير متاح':money(s.price)));ul.append(li);}sec.append(make('h3',cat),ul);return sec;}):[empty('ما في سناكات منشورة حالياً.')]));
}
async function request(path,body,access,method='POST'){
 const r=await fetch(endpoint+path,{cache:'no-store',method,headers:{apikey:publicKey,Accept:'application/json','Content-Type':'application/json',Authorization:'Bearer '+(access||publicKey)},...(method==='POST'?{body:JSON.stringify(body||{})}:{})});
 if(!r.ok)throw new Error('request_failed');try{return await r.json();}catch{return null;}
}
async function refresh(){
 if(inflight)return;inflight=true;$('refresh').disabled=true;
 try{
  const result=await request('/rest/v1/rpc/xo_customer_portal',{});if(!result||!Array.isArray(result.tables))throw Error('invalid_data');
  snapshot=result;lastSync=Date.now();const t=timeVal(result.serverTime);syncAnchor=Number.isFinite(t)?{server:t,local:performance.now()}:null;
  tables(result.tables);matches(result.matches);snacks(result.snacks);
  $('live').dataset.ok='true';$('live').textContent='بيانات محدّثة';$('notice').textContent='';
 }catch{
  $('live').dataset.ok='false';$('live').textContent='غير متصل';
  $('notice').textContent=lastSync?'آخر بيانات متاحة: '+clock.format(lastSync)+'. حالة الطاولات قد تكون تغيّرت.':'تعذّر تحميل بيانات XO. جرّب التحديث بعد شوي.';
  if(!snapshot){tables([]);matches([]);snacks([]);}
 }finally{inflight=false;$('refresh').disabled=false;}
}
const authSlot='xo-customer-session-v1';
let session=null,pending=null;try{const s=JSON.parse(sessionStorage.getItem(authSlot)||'null');if(s?.access_token&&s?.user?.phone_confirmed_at&&Number(s.expires_at)>Date.now()/1000)session=s;}catch{}
function remember(s){session=s;try{if(s)sessionStorage.setItem(authSlot,JSON.stringify(s));else sessionStorage.removeItem(authSlot);}catch{}}
function phoneValue(v){const digits=String(v).replace(/[٠-٩]/g,d=>String('٠١٢٣٤٥٦٧٨٩'.indexOf(d))).trim().replace(/[ ()-]/g,'');const p=digits.startsWith('09')?'+963'+digits.slice(1):digits;return /^\+[1-9]\d{8,14}$/.test(p)?p:null;}
function input(form,title,name,type,max,autocomplete){const label=make('label',title),i=make('input');i.name=name;i.type=type;i.maxLength=max;i.required=true;i.autocomplete=autocomplete;if(name!=='name')i.dir='ltr';if(name==='token')i.inputMode='numeric';label.append(i);form.append(label);return i;}
function account(){
 const main=$('account');main.replaceChildren();
 if(!enableCustomerSms){main.append(make('h3','تسجيل الدخول مو مفعّل بعد'),make('p','التصفح ما بده حساب. تسجيل الدخول باسمك ورقمك بدّه رمز SMS لتأكيد ملكية الرقم.','hint'));return;}
 if(session){
  main.append(make('h3',session.user.user_metadata?.display_name||'أهلاً في XO'),make('p','رقم هاتفك مؤكد.','hint'));const b=make('button','تسجيل خروج');b.type='button';b.onclick=async()=>{const token=session.access_token;remember(null);pending=null;account();try{await request('/auth/v1/logout?scope=local',{},token);}catch{}};main.append(b);return;
 }
 const f=make('form'),note=make('p',null,'notice');note.setAttribute('role','status');
 if(pending){main.append(make('h3','أدخل رمز SMS'),make('p','الرمز بيثبت إن الرقم إلك. ما تشاركه مع حدا.','hint'));input(f,'رمز التحقق','token','text',8,'one-time-code');}
 else {main.append(make('h3','ادخل باسمك ورقمك'),make('p','منبعتلك رمز تحقق لتفتح حسابك. اكتب رقمك السوري أو استخدم رمز الدولة.','hint'));input(f,'اسمك','name','text',70,'name');input(f,'رقم الموبايل','phone','tel',26,'tel');}
 const actions=make('div',null,'auth-actions'),submit=make('button',pending?'تحقّق وادخل':'أرسل رمز SMS','primary');submit.type='submit';actions.append(submit);
 if(pending){const edit=make('button','غيّر الرقم');edit.type='button';edit.onclick=()=>{pending=null;account();};actions.append(edit);}f.append(actions,note);main.append(f);
 f.onsubmit=async e=>{e.preventDefault();if(submit.disabled)return;const data=new FormData(f);submit.disabled=true;
 try{
  if(!pending){
   const name=String(data.get('name')).trim(),phone=phoneValue(data.get('phone'));if(!phone||name.length<2){note.textContent='تأكد من الاسم ورقم الموبايل.';return;}
   await request('/auth/v1/otp',{phone,create_user:true,data:{display_name:name}});pending={phone};account();
  }else{
   const token=String(data.get('token')).trim();if(!/^\d{6}$/.test(token)){note.textContent='اكتب رمز التحقق من 6 أرقام.';return;}
   const s=await request('/auth/v1/verify',{phone:pending.phone,token,type:'sms'});
   if(!s?.access_token||!s?.user?.phone_confirmed_at)throw Error('not_verified');remember(s);pending=null;account();
  }
 }catch{note.textContent=pending?'تعذّر التحقق. تأكد من الرمز أو اطلب رمزاً جديداً.':'ما قدرنا نرسل الرمز. تحقق من الرقم وجرّب لاحقاً.';}finally{submit.disabled=false;}
 };
}
const refreshVisible=()=>{if(!document.hidden){void refresh();updateTimers();}};
window.addEventListener('hashchange',()=>{nav();refreshVisible();});
document.addEventListener('visibilitychange',refreshVisible);
window.addEventListener('pageshow',refreshVisible);
window.addEventListener('focus',refreshVisible);
window.addEventListener('online',refreshVisible);
try{const signal=new BroadcastChannel('xo-public-signal');signal.addEventListener('message',e=>{if(e.data==='refresh')refreshVisible();});}catch{}
$('refresh').onclick=refresh;
nav();account();refreshVisible();
setInterval(refreshVisible,4000);
setInterval(updateTimers,1000);
