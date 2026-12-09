/** Fixed authored controls only. No arbitrary DSP graph, audio creation or runtime claim. */
import {assert,fields} from './safety.ts';
export interface FixedSidechainDefinition {schema:'bugu.sme.fixed-sidechain-author/v1';profile:'v3_stinger_fixed_bus_sidechain_v1';music_gain_db:number;sidechain_enabled:boolean}
export function musicGainDb(value:unknown):number {assert(Number.isSafeInteger(value)&&Number(value)>=-60&&Number(value)<=0,'invalid_sidechain','Music gain must be an integer from -60 to 0 dB.');return Number(value)||0;}
export function sidechainEnabled(value:unknown):boolean {assert(typeof value==='boolean','invalid_sidechain','Sidechain enable must be a boolean.');return value;}
/** Scan original JSON lexemes before conversion: no duplicate/escaped keys,
 * rounded fractions, exponent forms, numeric strings or additional fields. */
export function parseFixedSidechainDefinition(input:unknown):FixedSidechainDefinition {
 assert(typeof input==='string'&&Buffer.byteLength(input)>0&&Buffer.byteLength(input)<=1024,'invalid_sidechain','Invalid fixed sidechain definition size.');
 const token=/[\x20\t\r\n]*("(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*")[\x20\t\r\n]*:[\x20\t\r\n]*("(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"|-?(?:0|[1-9][0-9]*)|true|false)[\x20\t\r\n]*/y;
 let at=0;const data:Record<string,unknown>=Object.create(null);const ws=()=>{while(/[\x20\t\r\n]/.test(input[at]||'!'))at++;};
 ws();assert(input[at++]==='{','invalid_sidechain','Expected fixed sidechain JSON object.');
 for(let i=0;i<4;i++){token.lastIndex=at;const match=token.exec(input);assert(match,'invalid_sidechain','Expected four typed sidechain fields.');at=token.lastIndex;const key=JSON.parse(match[1]) as string;assert(!Object.hasOwn(data,key),'invalid_sidechain','Duplicate sidechain field.');data[key]=JSON.parse(match[2]);assert(input[at++]===(i===3?'}':','),'invalid_sidechain','Expected exactly four sidechain fields.');}
 ws();assert(at===input.length,'invalid_sidechain','Unexpected sidechain definition content.');
 const d=fields(data,['schema','profile','music_gain_db','sidechain_enabled']);
 assert(d.schema==='bugu.sme.fixed-sidechain-author/v1'&&d.profile==='v3_stinger_fixed_bus_sidechain_v1','invalid_sidechain','Unsupported fixed sidechain source profile.');
 return {schema:d.schema,profile:d.profile,music_gain_db:musicGainDb(d.music_gain_db),sidechain_enabled:sidechainEnabled(d.sidechain_enabled)};
}
/** Presence is a composition requirement even when its bypass is authored off. */
export function rejectFixedSidechainBuild(draft:{fixed_sidechain?:unknown}):void {
 assert(draft.fixed_sidechain===undefined,'unsupported_sidechain_build','Dedicated sidechain media Build is not connected to this editor.',409);
}
