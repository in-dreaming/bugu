/** One bounded binary envelope. Header names are shared, upload dialect is not. */
import type {IncomingMessage} from 'node:http';
import {assert,hashString,identity,sha256} from './safety.ts';
import {WAV_PREPARATION_LIMITS as L} from './wav_preparation.ts';
export interface WavPreparationUpload {requestId:string;instanceId:string;archiveSha256:string;archiveBytes:number}
export function wavPreparationUpload(req:Pick<IncomingMessage,'headers'>,instanceId:string):WavPreparationUpload {
 const h=req.headers;
 assert(h['content-type']==='application/octet-stream','content_type','Use application/octet-stream.',415);
 assert(h['content-encoding']===undefined&&h['transfer-encoding']===undefined,'content_encoding','Encoded or chunked preparation uploads are unsupported.',415);
 assert(h['x-bugu-import-name']===undefined,'invalid_fields','Preparation does not accept project names.');
 const requestId=identity(h['x-bugu-request-id']),archiveSha256=hashString(h['x-bugu-archive-sha256']);
 assert(h['x-bugu-instance-id']===instanceId,'preparation_instance_mismatch','This request belongs to another server instance. Inspect retained evidence before retrying.',409);
 const bytes=h['x-bugu-archive-bytes'];assert(typeof bytes==='string'&&/^[1-9][0-9]*$/.test(bytes),'invalid_preparation_size','An exact envelope byte count is required.');
 const archiveBytes=Number(bytes);assert(Number.isSafeInteger(archiveBytes)&&archiveBytes>=24&&archiveBytes<=L.uploadBytes,'preparation_limit','Preparation upload exceeds its byte limit.',413);
 assert(h['content-length']===bytes,'preparation_size_mismatch','Content-Length must match the envelope byte count.');return {requestId,instanceId,archiveSha256,archiveBytes};
}
export async function readWavPreparationBody(req:AsyncIterable<Buffer>,request:WavPreparationUpload):Promise<Buffer>{
 assert(Number.isSafeInteger(request.archiveBytes)&&request.archiveBytes>=24&&request.archiveBytes<=L.uploadBytes,'preparation_limit','Invalid bounded preparation upload size.',413);hashString(request.archiveSha256);
 const bytes=Buffer.allocUnsafe(request.archiveBytes);let size=0;
 for await(const part of req){assert(Buffer.isBuffer(part)&&size+part.length<=bytes.length,'preparation_size_mismatch','Preparation upload exceeds its declared size.',413);part.copy(bytes,size);size+=part.length;}
 assert(size===bytes.length,'preparation_size_mismatch','Preparation upload was truncated.');assert(sha256(bytes)===request.archiveSha256,'preparation_hash_mismatch','Preparation envelope SHA-256 differs.');return bytes;
}
