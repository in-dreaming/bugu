/** Public signatures of the shared production .mjs asset implementation. */
export const WEB_MODULES: readonly string[];
export const WEB_ASSETS: readonly string[];
export function webSource(root:string,name:string):string;
export function transformWebSource(input:string):string;
export function verifyWebAssets(root:string):Promise<void>;
export function generateWebAssets(root:string):Promise<void>;
