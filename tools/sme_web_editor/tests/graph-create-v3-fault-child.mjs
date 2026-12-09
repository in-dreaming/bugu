// Test-only genuine native publication barriers; no production fault switch.
import fs from 'node:fs';
import path from 'node:path';
import {syncBuiltinESMExports} from 'node:module';
const [configFile,window]=process.argv.slice(2);
if(!['stage-before','stage-after','final-before','final-after','invalid-policy','normal'].includes(window))throw Error('Invalid creation test window.');
const open=fs.promises.open,rename=fs.promises.rename;let armed=false;
process.on('message',message=>{if(message==='arm'){armed=true;process.send({armed:true});}});
async function pause(stage,file){
 const dir=path.dirname(file),output=path.join(dir,stage.startsWith('stage')?'recipe-stage':'created-project');
 if(!(await fs.promises.stat(output)).isDirectory())throw Error('Native publication output absent at barrier.');
 armed=false;process.send({barrier:stage,file,output});await new Promise(()=>{});
}
fs.promises.open=async(file,...args)=>{
 const leaf=path.basename(String(file));
 if(armed&&window==='stage-before'&&leaf==='recipe-stage-receipt.json')await pause(window,String(file));
 const handle=await open(file,...args);
 if(armed&&window==='stage-after'&&leaf==='recipe-stage-receipt.json'){
  const close=handle.close.bind(handle);handle.close=async()=>{await close();await pause(window,String(file));};
 }
 if(armed&&window==='invalid-policy'&&leaf==='graph-create-policy.json'){
  const write=handle.writeFile.bind(handle);handle.writeFile=async()=>{armed=false;process.send({injected:'invalid-policy',file:String(file)});return write('{"schema":"deliberately-invalid-native-policy"}\n');};
 }
 return handle;
};
async function finalBarrier(stage,from,to){
 if(!armed||window!==`final-${stage}`||path.basename(String(to))!=='publication.json')return;
 const p=JSON.parse(await fs.promises.readFile(stage==='before'?from:to,'utf8'));
 if(p.status==='observed'&&p.receipt?.schema==='bugu.sme.edit-project-result/v3'&&p.receipt.project_published===true)await pause(window,String(to));
}
fs.promises.rename=async(from,to)=>{await finalBarrier('before',from,to);await rename(from,to);await finalBarrier('after',from,to);};
syncBuiltinESMExports();
const {startServer}=await import('../server.ts');
const server=await startServer(JSON.parse(await fs.promises.readFile(configFile,'utf8')));
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async message=>{if(message==='stop'){await server.close();process.disconnect();}});
