/** Raw upload boundary. Existing archive headers identify the whole stem upload, not a ZIP. */
import type {IncomingMessage} from 'node:http';
import type {ImportRequest} from './import_transport.ts';
import {assert,displayName,hashString,identity,sha256} from './safety.ts';
import {STEM_UPLOAD_LIMITS} from './stem_upload.ts';
export type StemUploadRequest=ImportRequest;
export function stemUploadRequest(req:Pick<IncomingMessage,'headers'>,instanceId:string):StemUploadRequest {
 const h=req.headers;assert(h['content-type']==='application/octet-stream','content_type','Use application/octet-stream.',415);assert(h['content-encoding']===undefined&&h['transfer-encoding']===undefined,'content_encoding','Encoded or chunked stem uploads are unsupported.',415);
 const requestId=identity(h['x-bugu-request-id']),archiveSha256=hashString(h['x-bugu-archive-sha256']);
 assert(h['x-bugu-instance-id']===instanceId,'import_instance_mismatch','This upload belongs to another server instance. Inspect its retained output before retrying.',409);
 const bytes=h['x-bugu-archive-bytes'];assert(typeof bytes==='string'&&/^[1-9][0-9]*$/.test(bytes),'invalid_import_size','A positive stem upload size is required.');const archiveBytes=Number(bytes);
 assert(Number.isSafeInteger(archiveBytes)&&archiveBytes>=12&&archiveBytes<=STEM_UPLOAD_LIMITS.uploadBytes,'import_limit','Stem upload exceeds the bounded upload size.',413);
 assert(h['content-length']===bytes,'import_size_mismatch','Content-Length must match the declared stem upload size.');
 const encoded=h['x-bugu-import-name'];assert(typeof encoded==='string'&&encoded.length<=200,'invalid_name','A project name is required.');let name:string;try{name=decodeURIComponent(encoded);}catch{assert(false,'invalid_name','Invalid encoded project name.');}
 return {requestId,name:displayName(name),archiveSha256,archiveBytes,instanceId};
}
export async function readStemUploadBody(req:AsyncIterable<Buffer>,request:StemUploadRequest):Promise<Buffer> {
 assert(Number.isSafeInteger(request.archiveBytes)&&request.archiveBytes>=12&&request.archiveBytes<=STEM_UPLOAD_LIMITS.uploadBytes,'import_limit','Invalid bounded stem upload size.',413);hashString(request.archiveSha256);
 // One bounded owned buffer also prevents stream chunk reuse from changing earlier bytes.
 let size=0;const bytes=Buffer.allocUnsafe(request.archiveBytes);for await(const part of req){assert(Buffer.isBuffer(part),'import_size_mismatch','Binary stem upload bytes are required.');assert(size+part.length<=request.archiveBytes,'import_size_mismatch','Stem upload exceeds its declared size.',413);part.copy(bytes,size);size+=part.length;}
 assert(size===request.archiveBytes,'import_size_mismatch','Stem upload was truncated.');assert(sha256(bytes)===request.archiveSha256,'import_hash_mismatch','Stem upload does not match its declared SHA-256.');return bytes;
}
