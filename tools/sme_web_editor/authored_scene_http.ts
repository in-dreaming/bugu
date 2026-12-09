/** HTTP admission checks only. Native source Map remains the frame authority. */
import {assert,fields} from './safety.ts';
import {manifestJson} from './stem_upload.ts';
export const AUTHORED_SCENE_POLICY='bugu.sme.authored-scene-policy/v1';
export function parseAuthoredScenePolicy(text:string):{schema:typeof AUTHORED_SCENE_POLICY;max_regions:number;max_source_frames:number}{
 assert(Buffer.byteLength(text)>0&&Buffer.byteLength(text)<=16*1024,'invalid_authored_policy','Invalid authored policy size.');
 const p=fields(manifestJson(Buffer.from(text)),['schema','max_regions','max_source_frames']);
 assert(p.schema===AUTHORED_SCENE_POLICY,'invalid_authored_policy','Expected explicit authored timing policy.');
 assert(typeof p.max_regions==='number'&&Number.isSafeInteger(p.max_regions)&&p.max_regions>=1&&p.max_regions<=8,'invalid_authored_policy','Invalid region budget.');
 assert(typeof p.max_source_frames==='number'&&Number.isSafeInteger(p.max_source_frames)&&p.max_source_frames>=1&&p.max_source_frames<=384000,'invalid_authored_policy','Invalid retained media frame budget.');
 return {schema:AUTHORED_SCENE_POLICY,max_regions:p.max_regions,max_source_frames:p.max_source_frames};
}
export function authoredPolicyPath(value:unknown):string {
 assert(typeof value==='string'&&value.length>0&&Buffer.byteLength(value)<=255&&!value.startsWith('/')&&!value.includes('\\')&&!/[\x00-\x1f\x7f]/.test(value)&&!value.split('/').some(p=>p===''||p==='.'||p==='..'),'invalid_authored_policy_path','Choose a safe relative policy file.');return value;
}
