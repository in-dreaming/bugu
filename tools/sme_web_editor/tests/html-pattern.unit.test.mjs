import test from 'node:test';
import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
test('branch name HTML patterns compile under browser Unicode sets and enforce their alphabet',async()=>{
 const html=await readFile(new URL('../web/index.html',import.meta.url),'utf8');
 const patterns=[...html.matchAll(/<input\b[^>]*id="(?:import-name|save-name|create-name)"[^>]*pattern="([^"]+)"/g)].map(m=>m[1]);assert.equal(patterns.length,3);
 for(const pattern of patterns){const re=new RegExp(`^(?:${pattern})$`,'v');
  for(const name of ['a','Sidechain browser minus12','branch-1_2','a'.repeat(48)])assert.equal(re.test(name),true,name);
  for(const name of ['','-branch','branch!','a'.repeat(49),'场景'])assert.equal(re.test(name),false,name);
 }
});
