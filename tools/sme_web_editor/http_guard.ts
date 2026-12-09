import type { IncomingMessage } from 'node:http';
import { timingSafeEqual } from 'node:crypto';
import { LIMITS } from './contracts.ts';
import { ApiError, assert, record } from './safety.ts';
export type RequestHead = Pick<IncomingMessage,'headers'|'method'|'url'> & {rawHeaders?: string[]};
/** Pure authority check shared by all production routes and boundary tests. */
export function validateRequest(req:RequestHead,authority:{host:string;origin:string;token:string}):{url:string;api:boolean} {
  const {host,origin,token}=authority;
  for(const key of ['x-bugu-stinger-media-replace','x-bugu-stinger-attach','x-bugu-media-manifest','host','origin','x-bugu-token','content-length','content-type','x-bugu-request-id','x-bugu-import-name','x-bugu-archive-sha256','x-bugu-archive-bytes','x-bugu-instance-id'])if(req.rawHeaders){let count=0;for(let i=0;i<req.rawHeaders.length;i+=2)if(req.rawHeaders[i].toLowerCase()===key)count++;assert(count<=1,'duplicate_header','Duplicate authority headers are forbidden.',400);}
  assert(req.headers.host===host,'invalid_host','Only this launch loopback host is accepted.',403);
  assert(req.url&&req.url.startsWith('/')&&!req.url.includes('?')&&!req.url.includes('#')&&!req.url.includes('%')&&!req.url.includes('\\'),'invalid_route','Unsupported URL.',400);
  const url=req.url,api=url.startsWith('/api/');assert(req.method==='GET'||req.method==='POST','method_not_allowed','Only GET and POST are supported.',405);
  if(req.headers.origin!==undefined)assert(req.headers.origin===origin,'invalid_origin','Cross-origin requests are forbidden.',403);
  if(req.headers['sec-fetch-site'])assert(req.headers['sec-fetch-site']==='same-origin'||req.headers['sec-fetch-site']==='none','invalid_origin','Cross-site requests are forbidden.',403);
  if(api){const supplied=req.headers['x-bugu-token'];assert(typeof supplied==='string'&&Buffer.byteLength(supplied)===Buffer.byteLength(token)&&timingSafeEqual(Buffer.from(supplied),Buffer.from(token)),'unauthorized','A valid launch token is required.',401);if(req.method==='POST')assert(req.headers.origin===origin,'invalid_origin','Writes require the exact loopback Origin.',403);}
  return {url,api};
}
export async function readRequestBody(req:Pick<IncomingMessage,'headers'> & AsyncIterable<Buffer>):Promise<Record<string,unknown>> {
  assert(req.headers['content-type']==='application/json','content_type','Use application/json.',415);assert(!req.headers['content-encoding'],'content_encoding','Encoded request bodies are unsupported.',415);
  if(req.headers['content-length'])assert(/^\d+$/.test(req.headers['content-length'])&&Number(req.headers['content-length'])<=LIMITS.bodyBytes,'body_limit','Request body exceeds 64 KiB.',413);
  let bytes=0;const chunks:Buffer[]=[];for await(const chunk of req){bytes+=chunk.length;assert(bytes<=LIMITS.bodyBytes,'body_limit','Request body exceeds 64 KiB.',413);chunks.push(chunk);}
  try{return record(JSON.parse(Buffer.concat(chunks).toString('utf8')));}catch(e){if(e instanceof ApiError)throw e;throw new ApiError(400,'invalid_json','Malformed JSON request.');}
}
