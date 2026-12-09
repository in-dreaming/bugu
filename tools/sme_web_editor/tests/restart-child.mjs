import { readFile } from 'node:fs/promises';
import { startServer } from '../server.ts';
const config=JSON.parse(await readFile(process.argv[2],'utf8'));
const server=await startServer(config);
process.send({origin:server.origin,token:server.token,pid:process.pid});
process.on('message',async msg=>{if(msg==='stop'){await server.close();process.send({stopped:true});process.disconnect();}});
