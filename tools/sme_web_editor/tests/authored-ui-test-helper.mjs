/** Exact production helper for legacy tests that deliberately evaluate app fragments. */
import {readFile} from 'node:fs/promises';
import {stripTypeScriptTypes} from 'node:module';
import vm from 'node:vm';
const text=await readFile(new URL('../web/app.ts',import.meta.url),'utf8');
const start=text.indexOf('function isAuthoredTiming('),end=text.indexOf('let authoredBuffer',start);
if(start<0||end<=start)throw new Error('Authored UI helper extraction changed');
export const isAuthoredTiming=vm.runInNewContext(stripTypeScriptTypes(text.slice(start,end),{mode:'strip'})+'\nisAuthoredTiming');
