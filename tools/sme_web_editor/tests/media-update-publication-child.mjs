// Test-only: native publication has finished; stop at its observed-receipt rename.
import fs from 'node:fs';
import path from 'node:path';
import {syncBuiltinESMExports} from 'node:module';
const [configFile,window]=process.argv.slice(2);
if(!['observed-before','observed-after','terminal-rename-failure','registration-rename-failure','registration-rollback-failure','normal'].includes(window))throw Error('Invalid test window.');
const rename=fs.promises.rename;let armed=false,registrationFailed=false;
process.on('message',message=>{if(message==='arm'){armed=true;process.send({armed:true});}});
async function barrier(stage,from,to){
 if(!armed||window!==`observed-${stage}`||path.basename(to)!=='publication.json')return;
 const value=JSON.parse(await fs.promises.readFile(stage==='before'?from:to,'utf8'));
 if(value.status!=='observed'||value.receipt?.schema!=='bugu.sme.media-update-result/v1'||value.receipt.project_published!==true)return;
 const published=path.join(path.dirname(to),'media-update-project');
 if(!(await fs.promises.stat(published)).isDirectory())throw Error('Observed receipt without native project output.');
 armed=false;process.send({barrier:window,receiptRenameFrom:from,receiptRenameTo:to,publication:value,publishedProject:published});
 await new Promise(()=>{});
}
fs.promises.rename=async(from,to)=>{if(registrationFailed&&window==='registration-rollback-failure'&&(path.basename(to)==='operation.json'||path.basename(path.dirname(to))==='sessions'))throw Object.assign(new Error('Injected persistent rollback receipt failure'),{code:'EIO'});if(armed&&(window==='registration-rename-failure'||window==='registration-rollback-failure')&&path.basename(to)==='media-update-registration.json'){armed=false;registrationFailed=true;throw Object.assign(new Error('Injected media registration rename failure'),{code:'EIO'});}if(armed&&window==='terminal-rename-failure'&&path.basename(to)==='operation.json'){const value=JSON.parse(await fs.promises.readFile(from,'utf8'));if(value.kind==='media-update'&&value.status==='succeeded'){armed=false;throw Object.assign(new Error('Injected media-update terminal rename failure'),{code:'EIO'});}}await barrier('before',from,to);await rename(from,to);await barrier('after',from,to);};
syncBuiltinESMExports();
const {startServer}=await import('../server.ts');
const server=await startServer(JSON.parse(await fs.promises.readFile(configFile,'utf8')));
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async message=>{if(message==='stop'){await server.close();process.disconnect();}});
