/** Binary upload boundary. No paths or executable choices come from HTTP. */
import type { IncomingMessage } from 'node:http';
import {assert,displayName,hashString,identity,sha256} from './safety.ts';
import {EXPORT_LIMITS} from './portable_export.ts';
export interface ImportRequest {requestId:string;name:string;archiveSha256:string;archiveBytes:number;instanceId:string}
export function importRequest(req:Pick<IncomingMessage,'headers'>,instanceId:string):ImportRequest {
 const h=req.headers;assert(h['content-type']==='application/zip','content_type','Use application/zip.',415);assert(!h['content-encoding']&&!h['transfer-encoding'],'content_encoding','Encoded or chunked ZIP uploads are unsupported.',415);
 const requestId=identity(h['x-bugu-request-id']),archiveSha256=hashString(h['x-bugu-archive-sha256']);
 assert(h['x-bugu-instance-id']===instanceId,'import_instance_mismatch','This upload belongs to another server instance. Inspect its retained output before retrying.',409);
 const bytes=h['x-bugu-archive-bytes'];assert(typeof bytes==='string'&&/^[1-9][0-9]*$/.test(bytes),'invalid_import_size','A positive archive size is required.');const archiveBytes=Number(bytes);
 assert(Number.isSafeInteger(archiveBytes)&&archiveBytes<=EXPORT_LIMITS.zipBytes,'import_limit','Portable ZIP exceeds 32 MiB.',413);
 assert(h['content-length']===bytes,'import_size_mismatch','Content-Length must match the declared ZIP size.');
 const encoded=h['x-bugu-import-name'];assert(typeof encoded==='string'&&encoded.length<=200,'invalid_name','A project name is required.');let name:string;try{name=decodeURIComponent(encoded);}catch{assert(false,'invalid_name','Invalid encoded project name.');}
 return {requestId,name:displayName(name),archiveSha256,archiveBytes,instanceId};
}
export async function readImportBody(req:AsyncIterable<Buffer>,request:ImportRequest):Promise<Buffer> {
 let size=0;const chunks:Buffer[]=[];for await(const part of req){size+=part.length;assert(size<=request.archiveBytes,'import_size_mismatch','ZIP upload exceeds its declared size.',413);chunks.push(part);}
 assert(size===request.archiveBytes,'import_size_mismatch','ZIP upload was truncated.');const bytes=Buffer.concat(chunks,size);assert(sha256(bytes)===request.archiveSha256,'import_hash_mismatch','ZIP upload does not match its declared SHA-256.');return bytes;
}
