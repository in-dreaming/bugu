import {isConstantTempo} from '../constant_tempo.ts';
import type {SessionSnapshot,MediaCatalog,MediaCatalogSource} from '../contracts.ts';
export interface MediaCatalogModel {session:SessionSnapshot|null;token:string;disabled:boolean;canAudition?:boolean;canStingerCatalog?:boolean;canStingerAudition?:boolean;onBeforePlayback?:()=>void;fetch?:typeof fetch}
export interface MediaCatalogHandle {update(model:MediaCatalogModel):void;stopPlayback():void;destroy():void}
const HASH=/^[a-f0-9]{64}$/;
const MAX_RESPONSE=256*1024;
const object=(v:unknown):v is Record<string,unknown>=>typeof v==='object'&&v!==null&&!Array.isArray(v);
const keys=(v:Record<string,unknown>,names:string[])=>Object.keys(v).length===names.length&&names.every(k=>Object.hasOwn(v,k));
const text=(v:unknown,max:number):v is string=>typeof v==='string'&&v.length>0&&new TextEncoder().encode(v).length<=max&&!/[\x00-\x1f\x7f]/.test(v)&&new TextDecoder().decode(new TextEncoder().encode(v))===v;
function stingerProfile(s:SessionSnapshot|null):boolean {
  if(!s||s.draft.schema!=='bugu.sme.web-draft/v3')return false;
  const d=s.draft,m=d.constant_tempo_stinger_edit;
  return !!d.stinger_overlay&&!d.cue_timing&&!d.fixed_sidechain&&isConstantTempo(d.constant_tempo)&&object(m)&&keys(m,['schema'])&&m.schema==='bugu.sme.constant-tempo-stinger-edit/v1';
}
function supported(s:SessionSnapshot|null):boolean {
  if(!s||s.draft.schema!=='bugu.sme.web-draft/v3'||s.draft.fixed_sidechain||s.draft.fixed_meter!==undefined||s.draft.fixed_meter_edit!==undefined)return false;
  const d=s.draft;
  if(d.stinger_overlay!==undefined||d.constant_tempo_stinger_edit!==undefined||d.constant_tempo_stinger_arrangement!==undefined)return stingerProfile(s);
  return true;
}
function identity(model:MediaCatalogModel):string {
  const s=model.session,d=s?.draft;
  return JSON.stringify([model.token,model.disabled,model.canAudition===true,model.canStingerCatalog===true,model.canStingerAudition===true,s?.locked,s?.operationId,s?.id,s?.projectId,s?.revision,d?.draft_sha256,d?.plan_sha256,d?.base_project_sha256,d?.schema==='bugu.sme.web-draft/v3'?d.authority_sha256:null,supported(s),d?.schema==='bugu.sme.web-draft/v3'?d.constant_tempo_stinger_edit:null,d?.schema==='bugu.sme.web-draft/v3'?d.constant_tempo:null]);
}
export function validateMediaCatalog(value:unknown,s:SessionSnapshot):MediaCatalog {
  const fail=():never=>{throw new Error('音源清单身份或内容无效，未显示未经核对的数据。');};
  if(!supported(s)||s.draft.schema!=='bugu.sme.web-draft/v3'||!object(value)||!keys(value,['schema','projectId','sessionId','revision','draftSha256','planSha256','baseProjectSha256','authoritySha256','ledgerSha256','licenseScope','sources']))return fail();
  const d=s.draft;
  if(value.schema!=='bugu.sme.media-catalog/v1'||value.projectId!==s.projectId||value.sessionId!==s.id||value.revision!==s.revision||value.draftSha256!==d.draft_sha256||value.planSha256!==d.plan_sha256||value.baseProjectSha256!==d.base_project_sha256||value.authoritySha256!==d.authority_sha256||value.licenseScope!=='user_declarations_not_independently_verified')return fail();
  if(![value.draftSha256,value.planSha256,value.baseProjectSha256,value.authoritySha256].every(v=>typeof v==='string'&&HASH.test(v))||(value.ledgerSha256!==null&&(typeof value.ledgerSha256!=='string'||!HASH.test(value.ledgerSha256)))||!Array.isArray(value.sources)||value.sources.length!==16)return fail();
  const ids=new Set<string>(),paths=new Set<string>();const sources:MediaCatalogSource[]=[];
  for(const row of value.sources){
    if(!object(row)||!keys(row,['soundId','relativePath','fileBytes','fileSha256','assignments','declaration',...(row.declaration==='user_declared'?['originalFilename','license']:[])])||!text(row.soundId,255)||ids.has(row.soundId)||!text(row.relativePath,1024)||paths.has(row.relativePath)||/[\\:]/.test(row.relativePath)||!row.relativePath.split('/').every(p=>p!==''&&p!=='.'&&p!=='..')||!Number.isSafeInteger(row.fileBytes)||Number(row.fileBytes)<=0||Number(row.fileBytes)>20*1024*1024||typeof row.fileSha256!=='string'||!HASH.test(row.fileSha256)||!Array.isArray(row.assignments))return fail();
    if(value.ledgerSha256===null?row.declaration!=='not_recorded':!['user_declared','existing_baseline'].includes(String(row.declaration)))return fail();
    if(row.declaration==='user_declared'&&(!text(row.originalFilename,255)||/[\\/]/.test(row.originalFilename)||['.','..'].includes(row.originalFilename)||!text(row.license,1024)))return fail();
    const assignments=d.states.flatMap(state=>state.layers.filter(layer=>layer.sound_id===row.soundId).map(layer=>({stateId:state.id,stateName:state.name,segmentId:state.segment_id,layerId:layer.id,layerName:layer.name,gainDb:layer.gain_db})));
    if(d.states.some(state=>state.layers.some(layer=>layer.sound_id===row.soundId&&layer.path!==row.relativePath))||row.assignments.length!==assignments.length)return fail();
    for(let i=0;i<assignments.length;i++){const got=row.assignments[i],expected=assignments[i];if(!object(got)||!keys(got,Object.keys(expected))||Object.entries(expected).some(([k,v])=>got[k]!==v))return fail();}
    ids.add(row.soundId);paths.add(row.relativePath);
    sources.push({soundId:row.soundId,relativePath:row.relativePath,fileBytes:Number(row.fileBytes),fileSha256:row.fileSha256,assignments,declaration:row.declaration as MediaCatalogSource['declaration'],...(row.declaration==='user_declared'?{originalFilename:String(row.originalFilename),license:String(row.license)}:{})});
  }
  const assigned=d.states.flatMap(state=>state.layers.map(layer=>layer.sound_id));
  if(!assigned.every(id=>ids.has(id)))return fail();
  if(d.layer_membership_edit){const retained=new Set([...assigned,...d.layer_membership_edit.available_sound_ids]);if(retained.size!==16||[...retained].some(id=>!ids.has(id)))return fail();}
  return {schema:'bugu.sme.media-catalog/v1',projectId:s.projectId,sessionId:s.id,revision:s.revision,draftSha256:d.draft_sha256,planSha256:d.plan_sha256,baseProjectSha256:d.base_project_sha256,authoritySha256:d.authority_sha256,ledgerSha256:value.ledgerSha256 as string|null,licenseScope:'user_declarations_not_independently_verified',sources};
}
async function readJSON(response:Response):Promise<unknown>{
  if(!/^application\/json(?:\s*;|$)/i.test(response.headers.get('content-type')||'')){await response.body?.cancel();throw new Error('音源清单服务未返回 JSON。');}
  const length=response.headers.get('content-length');
  if(length!==null&&(!/^\d+$/.test(length)||Number(length)>MAX_RESPONSE)){await response.body?.cancel();throw new Error('音源清单响应超过上限。');}
  if(!response.body)throw new Error('音源清单响应为空。');const reader=response.body.getReader(),parts:Uint8Array[]=[];let count=0;
  try{for(;;){const {done,value}=await reader.read();if(done)break;count+=value.length;if(count>MAX_RESPONSE)throw new Error('音源清单响应超过上限。');parts.push(value);}}catch(e){await reader.cancel().catch(()=>{});throw e;}finally{reader.releaseLock();}
  const bytes=new Uint8Array(count);let i=0;for(const part of parts){bytes.set(part,i);i+=part.length;}return JSON.parse(new TextDecoder('utf-8',{fatal:true}).decode(bytes));
}
const MAX_AUDIO=1024*1024;
// Bound bytes before allocation, then authenticate the full file independently of headers.
async function readSourceAudio(response:Response,row:MediaCatalogSource,signal:AbortSignal):Promise<Uint8Array<ArrayBuffer>>{
  const fail=async():Promise<never>=>{await response.body?.cancel().catch(()=>{});throw new Error('原始音源响应无效：格式、大小或来源校验失败。');};
  const length=response.headers.get('content-length');
  if((response.headers.get('content-encoding')!==null&&response.headers.get('content-encoding')?.toLowerCase()!=='identity')||response.headers.has('transfer-encoding')||!response.ok||!/^audio\/wav(?:\s*;|$)/i.test(response.headers.get('content-type')||'')||length===null||!/^\d+$/.test(length)||Number(length)!==row.fileBytes||row.fileBytes>MAX_AUDIO||response.headers.get('x-bugu-source-sha256')!==row.fileSha256||!response.body)return fail();
  const reader=response.body.getReader(),bytes=new Uint8Array(row.fileBytes);let count=0;
  const abort=()=>{void reader.cancel().catch(()=>{});};signal.addEventListener('abort',abort,{once:true});
  try{
    if(signal.aborted)throw new Error('已取消原始音源加载。');
    for(;;){const {done,value}=await reader.read();if(signal.aborted)throw new Error('已取消原始音源加载。');if(done)break;if(value.length>bytes.length-count)throw new Error('原始音源响应超过上限。');bytes.set(value,count);count+=value.length;}
    if(count!==row.fileBytes)throw new Error('原始音源响应大小不匹配。');
  }catch(e){await reader.cancel().catch(()=>{});throw e;}finally{signal.removeEventListener('abort',abort);reader.releaseLock();}
  const digest=await crypto.subtle.digest('SHA-256',bytes);
  if(signal.aborted)throw new Error('已取消原始音源加载。');
  if(Array.from(new Uint8Array(digest),v=>v.toString(16).padStart(2,'0')).join('')!==row.fileSha256)throw new Error('原始音源 SHA-256 校验失败。');
  return bytes;
}
export function mountMediaCatalog(container:HTMLElement,initial:MediaCatalogModel):MediaCatalogHandle{
  const doc=container.ownerDocument;
  const node=<K extends keyof HTMLElementTagNameMap>(tag:K,cls='',content=''):HTMLElementTagNameMap[K]=>{const n=doc.createElement(tag);n.className=cls;n.textContent=content;return n;};
  const root=node('section','panel media-catalog'),heading=node('h2','','音源清单与来源'),hint=node('p','muted','只读核对 16 个普通音乐音源、当前草稿中的配器位置和当前来源声明。Stinger 附件独立，不列入音乐音源池。清单核对不改变草稿或历史；重新核对会停止并释放已加载的原始音源。');
  const load=node('button','button','核对当前音源'),cancel=node('button','button','取消核对'),status=node('p','muted tiny'),list=node('div','media-catalog-list'),filter=node('select');
  load.type=cancel.type='button';load.dataset.mediaCatalogAction='load';cancel.dataset.mediaCatalogAction='cancel';filter.dataset.mediaCatalogControl='filter';filter.setAttribute('aria-label','筛选音源');status.setAttribute('role','status');status.setAttribute('aria-live','polite');
  for(const [value,label] of [['all','全部音源'],['unused','未分配音源'],['assigned','已分配音源'],['declared','已有用户声明']]){const option=node('option','',label);option.value=value;filter.append(option);}
  const audition=node('section','source-audition'),audioStatus=node('p','muted tiny','尚未加载原始音源。'),play=node('button','button','播放原始音源'),stop=node('button','button','停止并释放原始音源');
  audioStatus.setAttribute('role','status');audioStatus.setAttribute('aria-live','polite');
  play.type=stop.type='button';play.dataset.mediaCatalogAction='play-source';stop.dataset.mediaCatalogAction='stop-source';
  audition.append(node('h3','','原始音源试听'),node('p','muted','仅试听经核对的原始 WAV：48 kHz 单声道 PCM16、8 秒且不超过 1 MiB。不应用轨道增益或混音，不是 Live。加载完成后需再次点击播放。'),audioStatus,play,stop);
  root.append(heading,hint,load,cancel,filter,status,audition,list);container.append(root);
  let model=initial,owner=identity(model),generation=0,controller:AbortController|null=null,catalog:MediaCatalog|null=null,destroyed=false;
  let audioTimer:ReturnType<typeof setTimeout>|null=null;
  function clearAudioTimer(){if(audioTimer!==null){clearTimeout(audioTimer);audioTimer=null;}}
  let audioController:AbortController|null=null,audioGeneration=0,audio:HTMLAudioElement|null=null,audioUrl:string|null=null,audioReady=false,audioPlaying=false,selected:MediaCatalogSource|null=null;
  function releaseAudio(){
    clearAudioTimer();audioGeneration++;audioController?.abort();audioController=null;audioReady=false;audioPlaying=false;selected=null;
    if(audio){const old=audio;audio=null;old.pause();old.removeAttribute('src');old.load();old.remove();}
    if(audioUrl){URL.revokeObjectURL(audioUrl);audioUrl=null;}
    audioStatus.textContent='尚未加载原始音源。';
  }
  function renderAudio(){audition.hidden=!canAudition();play.disabled=blocked()||!canAudition()||!audioReady||audioPlaying;stop.disabled=!audio&&!audioController;stop.textContent=audioController?'取消原始音源加载':'停止并释放原始音源';}
  async function loadSource(row:MediaCatalogSource){
    if(blocked()||!canAudition()||controller||!catalog||!catalog.sources.includes(row))return;
    releaseAudio();const mine=audioGeneration,binding=owner,s=model.session!;selected=row;audioController=new AbortController();const signal=audioController.signal;
    const active=()=>!destroyed&&!signal.aborted&&mine===audioGeneration&&identity(model)===binding;
    audioTimer=setTimeout(()=>{if(!active())return;releaseAudio();audioStatus.textContent='原始音源加载或就绪等待超过 30 秒，已取消并释放。请手动重试。';renderAudio();},30_000);
    audioStatus.textContent=`正在加载并校验原始音源：${row.soundId}…`;renderAudio();
    try{
      if(row.fileBytes>MAX_AUDIO)throw new Error('此原始音源超过 1 MiB 试听上限。');
      const response=await (model.fetch||fetch)(`/api/sessions/${encodeURIComponent(s.id)}/source-audition`,{method:'POST',headers:{'Content-Type':'application/json','X-Bugu-Token':model.token},body:JSON.stringify({expectedRevision:s.revision,expectedSourceSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256,soundId:row.soundId,expectedFileSha256:row.fileSha256}),signal,credentials:'omit',cache:'no-store'});
      if(!active()){await response.body?.cancel().catch(()=>{});return;}
      const bytes=await readSourceAudio(response,row,signal);if(!active())return;
      audioUrl=URL.createObjectURL(new Blob([bytes],{type:'audio/wav'}));const element=node('audio');audio=element;element.preload='auto';element.hidden=true;
      const current=()=>active()&&audio===element;
      element.addEventListener('canplay',()=>{if(!current()||audioReady)return;clearAudioTimer();audioController=null;audioReady=true;audioStatus.textContent=`原始音源已就绪：${row.soundId}。点击播放；不应用增益或混音。`;renderAudio();});
      element.addEventListener('ended',()=>{if(!current())return;audioPlaying=false;audioStatus.textContent=`原始音源播放结束：${row.soundId}。可再次点击播放。`;renderAudio();});
      element.addEventListener('error',()=>{if(!current())return;releaseAudio();audioStatus.textContent='浏览器无法读取此原始 WAV，已释放音频。';renderAudio();});
      audition.append(element);element.src=audioUrl;audioStatus.textContent=`已校验原始音源：${row.soundId}，等待音频就绪…`;element.load();renderAudio();
    }catch(e){if(active()){releaseAudio();audioStatus.textContent=e instanceof Error?e.message:'原始音源加载失败。';renderAudio();}}
  }
  function canAudition(){return stingerProfile(model.session)?model.canStingerAudition===true:model.canAudition===true;}
  function blocked(){return destroyed||model.disabled||!model.token||!supported(model.session)||(stingerProfile(model.session)&&model.canStingerCatalog!==true)||!!model.session?.locked||!!model.session?.operationId;}
  function invalidate(){releaseAudio();generation++;controller?.abort();controller=null;catalog=null;filter.value='all';list.replaceChildren();}
  function render(){
    renderAudio();
    const busy=controller!==null;load.disabled=blocked()||busy;cancel.hidden=!busy;filter.hidden=!catalog;filter.disabled=busy;
    if(!supported(model.session))status.textContent='请打开普通、出口 Cue V3 或明确版本化的恒定 BPM Stinger 项目；不读取未版本化 Stinger、V1/V2 或固定侧链。';
    else if(blocked())status.textContent='当前不可核对音源。请等待操作结束并确认连接。';
    else if(busy)status.textContent='正在核对当前源文件、配器与声明…';
    else if(!catalog)status.textContent='点击核对后显示。声明未经独立核实，缺少当前声明不表示素材没有授权。';
    if(!catalog)return;
    const unused=catalog.sources.filter(row=>row.assignments.length===0).length,declared=catalog.sources.filter(row=>row.declaration==='user_declared').length;
    status.textContent=`已核对 16 个音源；${unused} 个未分配，${declared} 个有当前用户声明。来源声明不是授权证明。`;
    list.replaceChildren();
    const rows=catalog.sources.filter(row=>filter.value==='unused'?row.assignments.length===0:filter.value==='assigned'?row.assignments.length>0:filter.value==='declared'?row.declaration==='user_declared':true);
    if(!rows.length)list.append(node('p','muted','此筛选下没有音源。'));
    for(const row of rows){
      const card=node('article','media-catalog-source');card.dataset.soundId=row.soundId;
      card.append(node('h3','',row.soundId),node('p','mono',row.relativePath),node('p','tiny',`${row.fileBytes} bytes · SHA-256 ${row.fileSha256}`));
      const usage=node('ul');if(!row.assignments.length)usage.append(node('li','','当前未分配；原始文件仍保留在项目中。'));
      for(const a of row.assignments)usage.append(node('li','',`${a.stateName} [${a.stateId}] / ${a.layerName} [${a.layerId}] · ${a.gainDb} dB · segment ${a.segmentId}`));card.append(usage);
      if(row.declaration==='user_declared')card.append(node('p','','原始文件名（用户声明）：'+row.originalFilename),node('p','media-catalog-license','来源与授权声明（未经独立核实）：'+row.license));
      else card.append(node('p','muted',row.declaration==='existing_baseline'?'保留的基线音源；当前清单未记录用户来源声明。':'此项目没有当前媒体声明清单；未从历史 provenance 推断授权。'));
      if(canAudition()){const sourceLoad=node('button','button','加载此原始音源');sourceLoad.type='button';sourceLoad.dataset.mediaCatalogAction='load-source';sourceLoad.setAttribute('aria-label',`加载原始音源 ${row.soundId}`);sourceLoad.disabled=blocked()||busy||row.fileBytes>MAX_AUDIO;sourceLoad.addEventListener('click',()=>{void loadSource(row);});card.append(sourceLoad);}
      list.append(card);
    }
  }
  async function read(){
    if(blocked()||controller)return;invalidate();const mine=generation,binding=owner,s=model.session!;controller=new AbortController();const signal=controller.signal;render();
    const active=()=>!destroyed&&!signal.aborted&&generation===mine&&identity(model)===binding;
    try{const response=await (model.fetch||fetch)(`/api/sessions/${encodeURIComponent(s.id)}/media-catalog`,{method:'POST',headers:{'Content-Type':'application/json','X-Bugu-Token':model.token},body:JSON.stringify({expectedRevision:s.revision,expectedSourceSha256:s.draft.draft_sha256,expectedPlanSha256:s.draft.plan_sha256}),signal,credentials:'omit',cache:'no-store'});
      if(!active()){await response.body?.cancel().catch(()=>{});return;}const value=await readJSON(response);if(!active())return;
      if(!response.ok)throw new Error('核对失败，未显示清单。请重新确认当前项目与连接。');catalog=validateMediaCatalog(value,s);controller=null;render();
    }catch(e){if(active()){controller=null;render();status.textContent=e instanceof Error?e.message:'音源核对失败。';}}
  }
  play.addEventListener('click',()=>{
    if(blocked()||!canAudition()||!audioReady||audioPlaying||!audio||!selected)return;
    const current=audio,mine=audioGeneration,name=selected.soundId,binding=owner;audioPlaying=true;renderAudio();
    const stillCurrent=()=>audio===current&&mine===audioGeneration&&!blocked()&&canAudition()&&identity(model)===binding;
    try{model.onBeforePlayback?.();if(!stillCurrent()){if(audio===current){releaseAudio();renderAudio();}return;}
      void current.play().then(()=>{if(!stillCurrent()){if(audio===current){releaseAudio();renderAudio();}return;}audioStatus.textContent=`正在播放原始音源：${name}（无增益、无混音）。`;renderAudio();},()=>{if(!stillCurrent()){if(audio===current){releaseAudio();renderAudio();}return;}releaseAudio();audioStatus.textContent='原始音源播放未成功，已释放。请重新加载后手动播放。';renderAudio();});
    }catch{if(audio===current&&mine===audioGeneration){releaseAudio();audioStatus.textContent='原始音源播放未成功，已释放。';renderAudio();}}
  });
  stop.addEventListener('click',()=>{releaseAudio();renderAudio();});
  load.addEventListener('click',()=>{void read();});cancel.addEventListener('click',()=>{invalidate();render();});filter.addEventListener('change',render);
  render();return {stopPlayback(){releaseAudio();renderAudio();},update(next){if(destroyed)return;const nextOwner=identity(next);if(owner!==nextOwner){invalidate();owner=nextOwner;}model=next;render();},destroy(){if(destroyed)return;destroyed=true;invalidate();root.remove();}};
}
