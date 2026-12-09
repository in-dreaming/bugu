// Test-only process: actual writes, an IPC barrier around rename, then external SIGKILL.
import fs from 'node:fs';
import path from 'node:path';
import {syncBuiltinESMExports} from 'node:module';
const [configFile, window] = process.argv.slice(2);
const originalRename=fs.promises.rename;
let armed=false;
process.on('message',msg=>{if(msg==='arm'){armed=true;process.send({armed:true});}});
async function barrier(stage,from,to){
 if(!armed)return;
 const value=JSON.parse(await fs.promises.readFile(stage==='before'?from:to,'utf8'));
 const leaf=path.basename(to);
 const isFinal=value.revision===3&&value.operationId===null;
 const hit=(window===`snapshot-${stage}`&&leaf.endsWith('.json')&&!leaf.endsWith('.restart.json')&&isFinal)
  ||(window===`restart-${stage}`&&leaf.endsWith('.restart.json')&&isFinal)
  ||(window===`terminal-${stage}`&&leaf==='operation.json'&&value.status==='succeeded'&&value.receiptStatus==='persisted'&&value.session?.revision===3)
  ||(window===`publication-${stage}`&&leaf==='publication.json'&&value.status==='unknown');
 if(hit){armed=false;process.send({barrier:window,file:to,value});await new Promise(()=>{});}
}
fs.promises.rename=async(from,to)=>{await barrier('before',from,to);await originalRename(from,to);await barrier('after',from,to);};
syncBuiltinESMExports();
const {startServer}=await import('../server.ts');
const server=await startServer(JSON.parse(await fs.promises.readFile(configFile,'utf8')));
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async msg=>{if(msg==='stop'){await server.close();process.disconnect();}});
