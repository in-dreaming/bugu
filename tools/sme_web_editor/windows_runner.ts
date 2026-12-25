// Trusted local ordinary V3 process backend. No HTTP capability is opened by
// this module: the server/workspace layer must explicitly acquire a context.
import { spawn } from 'node:child_process';
import * as fs from 'node:fs/promises';
import path from 'node:path';
import type { ExecutablePin } from './contracts.ts';
import { LIMITS } from './contracts.ts';
import { ApiError, assert } from './safety.ts';
import type { RunControl, RunResult } from './runner.ts';
import { startWindowsSupervisor, verifyWindowsPin } from './windows_supervisor.mjs';

const SCHEMA='bugu.sme.windows-private-workspace/v1';
const ID=/^[a-f0-9]{48}$/;
const HASH=/^[a-f0-9]{64}$/;
const SAFE_NAME=/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/;
/** Drive-rooted canonical path only, not UNC/device/ADS/relative aliases. */
export function windowsAbsolute(value:unknown):string {
  assert(typeof value==='string'&&value.length>=4&&value.length<=4096&&/^[A-Za-z]:\\/.test(value)&&
    value===path.win32.normalize(value)&&!value.includes('/')&&!/[\x00-\x1f\x7f]/.test(value),'unsafe_path','Canonical Windows drive path required.');
  const parts=value.slice(3).split('\\');
  assert(parts.every(x=>x.length>0&&x.length<=255&&!/[<>:"|?*]/.test(x)&&x===x.trim()&&!x.endsWith('.')&&
    !/^(CON|PRN|AUX|NUL|CONIN\$|CONOUT\$|COM[0-9¹²³]|LPT[0-9¹²³])(?:\.|$)/i.test(x)),'unsafe_path','Unsafe Windows path component.');
  return value;
}
function within(root:string,value:string):boolean {
  const relative=path.win32.relative(root,value);
  return relative===''||(!relative.startsWith('..\\')&&relative!=='..'&&!path.win32.isAbsolute(relative));
}
function same(a:string,b:string):boolean{return a.toLowerCase()===b.toLowerCase();}
function pinValue(value:ExecutablePin):Readonly<ExecutablePin> {
  assert(value&&typeof value==='object'&&HASH.test(value.sha256),'invalid_executable','A SHA-256 executable pin is required.');
  return Object.freeze({path:windowsAbsolute(value.path),sha256:value.sha256});
}
async function trustedPath(value:string,kind:'file'|'directory'):Promise<void> {
  let current=value.slice(0,3);
  for(const component of value.slice(3).split('\\')){
    current=path.win32.join(current,component);
    const stat=await fs.lstat(current);
    assert(!stat.isSymbolicLink(),'unsafe_path','Reparse/link components are not allowed.');
  }
  const last=await fs.lstat(value);
  assert(kind==='file'?last.isFile():last.isDirectory(),'unsafe_path',`Expected ordinary ${kind}.`);
  assert(same(await fs.realpath(value),value),'unsafe_path','Path alias or identity changed.');
}
async function verifyTrustedPin(value:Readonly<ExecutablePin>):Promise<void> {
  try{await trustedPath(value.path,'file');await verifyWindowsPin(value);}
  catch(error){if(error instanceof ApiError)throw error;throw new ApiError(409,'executable_changed','A registered Windows executable is unavailable or no longer matches its launch pin.');}
}
/** Explicit native workspace reservation. The helper verifies its own PE pin
 * and actual NTFS chain; output identity is the authority, not merely a path.
 * Failure is conservative: never adopt or retry an existing name. */
async function provision(pin:Readonly<ExecutablePin>,argv:string[],cwd:string):Promise<string>{
  await verifyTrustedPin(pin);
  return await new Promise<string>((resolve,reject)=>{
    const proc=spawn(pin.path,['--self-sha',pin.sha256,...argv],{cwd,windowsHide:true,shell:false,stdio:['ignore','pipe','pipe']});
    const output:Buffer[]=[];let count=0,err=0,failed=false;
    const deadline=setTimeout(()=>{failed=true;proc.kill();},10000);
    proc.stdout.on('data',(b:Buffer)=>{count+=b.length;if(count>1024){failed=true;proc.kill();}else output.push(b);});
    proc.stderr.on('data',(b:Buffer)=>{err+=b.length;if(err>1024){failed=true;proc.kill();}});
    proc.once('error',()=>{failed=true;});
    proc.once('close',(code,signal)=>{
      clearTimeout(deadline);
      try{
        assert(!failed&&code===0&&signal===null&&err===0,'workspace_reservation_unconfirmed','Private workspace reservation was not confirmed. Preserve any created files.',409);
        const r=JSON.parse(Buffer.concat(output).toString('utf8'));
        assert(r&&Object.keys(r).sort().join('|')==='identity|schema|status'&&r.schema===SCHEMA&&r.status==='created'&&ID.test(r.identity),
          'workspace_reservation_unconfirmed','Invalid native reservation receipt; preserve the path.',409);
        resolve(r.identity);
      }catch(error){reject(error instanceof ApiError?error:new ApiError(409,'workspace_reservation_unconfirmed','Invalid native reservation receipt; preserve the path.'));}
    });
  });
}
export interface WindowsRunnerOptions {
  workRoot:string; supervisor:ExecutablePin; projectV3:ExecutablePin; runtimeV3:ExecutablePin;
  /** Trusted registered immutable external projects/plan roots only. */
  inputRoots:readonly string[];
  /** A lower bounded work cap may be used by a trusted local caller. */
  workBytes?:number;
}
type Role='projectV3'|'runtimeV3';
const CONTEXT=Symbol('native private workspace authority');
export class WindowsRunnerContext {
  readonly workRoot:string; readonly rootId:string; readonly workBytes:number;
  readonly supervisor:Readonly<ExecutablePin>; readonly projectV3:Readonly<ExecutablePin>; readonly runtimeV3:Readonly<ExecutablePin>;
  readonly inputRoots:readonly string[];
  #dirs=new Map<string,string>();
  #quarantined=new Set<string>(); #workspacePoisoned=false;
  private constructor(token:symbol,options:WindowsRunnerOptions,rootId:string,supervisor:Readonly<ExecutablePin>,project:Readonly<ExecutablePin>,runtime:Readonly<ExecutablePin>,roots:readonly string[]){
    assert(token===CONTEXT,'unsupported_platform','Native private workspace admission required.');
    this.workRoot=options.workRoot;this.rootId=rootId;this.workBytes=options.workBytes??LIMITS.workBytes;
    this.supervisor=supervisor;this.projectV3=project;this.runtimeV3=runtime;this.inputRoots=roots;Object.freeze(this);
  }
  static async create(options:WindowsRunnerOptions):Promise<WindowsRunnerContext>{
    assert(process.platform==='win32','unsupported_platform','Native Windows private runner is Windows-only.');
    const workRoot=windowsAbsolute(options.workRoot),supervisor=pinValue(options.supervisor),project=pinValue(options.projectV3),runtime=pinValue(options.runtimeV3);
    const workBytes=options.workBytes??LIMITS.workBytes;
    assert(Number.isSafeInteger(workBytes)&&workBytes>0&&workBytes<=LIMITS.workBytes,'work_limit','Invalid Windows work cap.');
    assert(Array.isArray(options.inputRoots)&&options.inputRoots.length>0&&options.inputRoots.length<=8,'invalid_fields','One to eight authorized project/plan roots are required.');
    const roots=Object.freeze(options.inputRoots.map(windowsAbsolute));
    for(const root of roots)await trustedPath(root,'directory');
    for(const p of [supervisor,project,runtime])await verifyTrustedPin(p);
    assert(new Set([supervisor.path,project.path,runtime.path].map(x=>x.toLowerCase())).size===3,'invalid_executable','Supervisor, Graph and Runtime pins must be distinct.');
    for(const item of [...roots,supervisor.path,project.path,runtime.path])
      assert(!within(item,workRoot)&&!within(workRoot,item),'output_input_conflict','Fresh workRoot must be disjoint from registered inputs and executable pins.');
    await trustedPath(path.win32.dirname(workRoot),'directory');
    const rootId=await provision(supervisor,['--provision-root',workRoot],path.win32.dirname(workRoot));
    return new WindowsRunnerContext(CONTEXT,{...options,workRoot,workBytes},rootId,supervisor,project,runtime,roots);
  }
  /** A direct operation child is created private by the native bootstrap; no
   * chmod-after-create, reuse, or adoption of pre-existing directory. */
  async provisionOperation(name:string):Promise<string>{
    assert(!this.#workspacePoisoned,'custody_unknown','Private workspace process custody is unknown; preserve it.',503);
    assert(SAFE_NAME.test(name),'invalid_id','Operation directory name must be a safe single component.');
    const dir=windowsAbsolute(path.win32.join(this.workRoot,name));
    assert(!this.#dirs.has(dir),'workspace_reservation_unconfirmed','An operation cannot adopt a prior directory.',409);
    const id=await provision(this.supervisor,['--provision-child',this.workRoot,this.rootId,name],this.workRoot);
    this.#dirs.set(dir,id);return dir;
  }
  binding(dir:string,label:string):{workRoot:string;rootId:string;cwdId:string;label:string;workCap:number}{
    assert(!this.#workspacePoisoned,'custody_unknown','Private workspace process custody is unknown; preserve it.',503);
    assert(!this.#quarantined.has(dir),'publication_unknown','Operation publication is unknown; preserve its directory.',503);
    const cwdId=this.#dirs.get(windowsAbsolute(dir));
    assert(cwdId&&/^[A-Za-z0-9_-]{1,64}$/.test(label),'workspace_reservation_unconfirmed','Operation directory has no native private reservation.',409);
    return {workRoot:this.workRoot,rootId:this.rootId,cwdId,label,workCap:this.workBytes};
  }
  quarantine(dir:string,custodyUnknown:boolean):void {
    this.#quarantined.add(dir);
    if(custodyUnknown)this.#workspacePoisoned=true;
  }
  role(pin:ExecutablePin):Role {
    const found=(['projectV3','runtimeV3'] as const).find(role=>same(this[role].path,windowsAbsolute(pin.path))&&this[role].sha256===pin.sha256);
    assert(found,'v3_tool_unavailable','Only the two pinned ordinary Windows V3 native roles are admitted.',409);
    return found;
  }
}
export function windowsOrdinaryArgv(ctx:Pick<WindowsRunnerContext,'inputRoots'|'workRoot'>,role:Role,argv:readonly string[],dir:string):{args:string[];publishes:boolean;operation:string}{
  windowsAbsolute(dir);
  assert(argv.length>0&&argv.length<=10&&argv.length%2===0,'invalid_argument','Bounded ordinary native arguments required.');
  const fields=new Map<string,string>();
  for(let i=0;i<argv.length;i+=2){
    const key=argv[i],value=argv[i+1];assert(typeof value==='string'&&!fields.has(key),'invalid_argument','Duplicate or invalid native argument.');
    fields.set(key,value);
  }
  const allowed=role==='runtimeV3'?['--bundle','--output-dir']:['--operation','--project','--plan','--policy','--output-dir'];
  assert([...fields.keys()].every(key=>allowed.includes(key)),'invalid_argument','Only ordinary role arguments are admitted.');
  const operation=role==='runtimeV3'?'runtime':fields.get('--operation')??'';
  const publishes=['init','save','build','runtime'].includes(operation);
  assert((role==='runtimeV3'&&operation==='runtime')||(role==='projectV3'&&['read','apply','preview','init','save','build'].includes(operation)),'invalid_argument','Unsupported ordinary Graph operation.');
  const input=windowsAbsolute(fields.get(role==='runtimeV3'?'--bundle':'--project'));
  assert(role==='runtimeV3'?within(dir,input)&&!same(dir,input):ctx.inputRoots.some(root=>within(root,input))||within(dir,input),
    'unsafe_path','Native input must be within its registered authority or this operation.');
  if(fields.has('--plan')){
    const plan=windowsAbsolute(fields.get('--plan'));
    assert(operation!=='init'&&(ctx.inputRoots.some(root=>within(root,plan))||within(dir,plan)),'unsafe_path','Native plan is outside registered authority.');
  }
  assert((operation==='init')===fields.has('--policy')&&(!fields.has('--policy')||/^[A-Za-z0-9][A-Za-z0-9_.-]{0,63}$/.test(fields.get('--policy')!)),
    'invalid_argument','Ordinary init requires a safe project-relative policy.');
  assert((operation!=='apply'||fields.has('--plan'))&&publishes===fields.has('--output-dir'),'invalid_argument','Invalid ordinary operation output/plan.');
  if(publishes){
    const destination=windowsAbsolute(fields.get('--output-dir'));
    assert(same(path.win32.dirname(destination),dir)&&!within(input,destination)&&!same(input,destination),
      'output_input_conflict','Native output must be a new direct operation child, outside the input.');
  }
  return {args:[...argv,...(publishes?['--windows-private-output','v1']:[])],publishes,operation};
}
export function windowsPublicationUnknown(stderr:string):boolean {
  return /\b(?:windows_terminal|windows_publication)=unknown\b/.test(stderr);
}
function detail(stderr:Buffer,exitCode:number|null){return {stderr:stderr.subarray(0,2048).toString('utf8'),stderrTruncated:stderr.length>2048,exitCode,signal:null};}
/** Exactly the production runChild contract. Process cleanup never implies a
 * successful native publication; keep separate uncertainty flags for server. */
export async function runWindowsChild(ctx:WindowsRunnerContext,pin:ExecutablePin,argv:readonly string[],dir:string,label:string,timeout:number,control:RunControl,workRoot:string):Promise<RunResult>{
  assert(ctx instanceof WindowsRunnerContext&&same(windowsAbsolute(workRoot),ctx.workRoot),'workspace_reservation_unconfirmed','Explicit private workspace context required.',409);
  const role=ctx.role(pin),binding=ctx.binding(dir,label),command=windowsOrdinaryArgv(ctx,role,argv,dir);
  if(control.custodyUnknown)throw new ApiError(503,'custody_unknown','Prior native process custody is unconfirmed; preserve the operation.');
  if(control.publicationUnknown)throw new ApiError(503,'publication_unknown','Prior native publication is unconfirmed; preserve the operation.');
  if(control.cancelRequested)throw new ApiError(409,'cancelled','Operation was cancelled.');
  const remaining=LIMITS.logBytes-control.logBytes;assert(Number.isSafeInteger(remaining)&&remaining>0&&remaining<=LIMITS.logBytes,'log_limit','Operation log budget exhausted.',409);
  await verifyTrustedPin(ctx[role]);await verifyTrustedPin(ctx.supervisor);
  if(control.cancelRequested)throw new ApiError(409,'cancelled','Operation was cancelled.');
  let op;
  try{op=await startWindowsSupervisor({supervisor:ctx.supervisor,child:ctx[role],argv:command.args,cwd:dir,logDir:dir,timeoutMs:timeout,cap:remaining,privateBinding:binding});}
  catch{throw new ApiError(409,'windows_preflight_rejected','Native launcher preflight was rejected; retained filesystem evidence was not reused.');}
  control.terminate=()=>op.cancel();
  if(control.cancelRequested)op.cancel();
  try{
    const result=await op.completion;
    control.logBytes+=result.stdout.length+result.stderr.length;
    if(result.status==='unknown'){
      control.custodyUnknown=true;ctx.quarantine(dir,true);
      if(command.publishes)control.publicationUnknown=true;
      throw new ApiError(503,'custody_unknown','Process cleanup could not be confirmed. Preserve its working directory and stop the server before restarting.');
    }
    if(result.status==='rejected')throw new ApiError(409,result.reason,'Native workspace/executable admission was rejected before spawn.');
    if(result.status==='interrupted'){
      if(command.publishes){control.publicationUnknown=true;ctx.quarantine(dir,false);}
      throw new ApiError(422,control.cancelRequested?'cancelled':result.reason,'Native operation interrupted after confirmed process cleanup; outputs remain quarantined.',detail(result.stderr,result.exitCode));
    }
    const out={stdout:result.stdout.toString('utf8'),stderr:result.stderr.toString('utf8')};
    if(result.exitCode!==0){
      if(command.publishes&&windowsPublicationUnknown(out.stderr)){
        control.publicationUnknown=true;ctx.quarantine(dir,false);
        throw new ApiError(503,'publication_unknown','Native publication may have occurred without a verified terminal. Preserve output; do not retry or register it.',detail(result.stderr,result.exitCode));
      }
      throw new ApiError(422,'process_failed',`Executable failed (${result.exitCode}); retained logs contain the details.`,detail(result.stderr,result.exitCode));
    }
    if(command.publishes){
      let verified=false;
      if(role==='runtimeV3')verified=out.stderr===''&&out.stdout.trimEnd().split(/\r?\n/).at(-1)==='windows_runtime=passed windows_custody=closed windows_publication=published';
      else try{
        const receipt=JSON.parse(out.stdout);
        verified=out.stderr===''&&(command.operation==='build'?receipt.schema==='bugu.sme.scene-author-result/v3'&&receipt.scope==='compiled_bundle_integrity_not_runtime_admission':
          receipt.schema==='bugu.sme.edit-project-result/v3'&&receipt.project_published===true);
      }catch{/* Unconfirmed even with exit 0. */}
      if(!verified){control.publicationUnknown=true;ctx.quarantine(dir,false);throw new ApiError(503,'publication_unknown','Native publication result is not confirmed; outputs remain quarantined.');}
    }
    return out;
  }finally{delete control.terminate;}
}
