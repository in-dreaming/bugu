/** Launch argument guard only; never imports Playwright or starts Chromium. */
import test from 'node:test';import assert from 'node:assert/strict';import {validateBrowserLaunch} from './authored-timing-browser-inspect.mjs';
const args=['--headless','--remote-debugging-pipe','--no-startup-window','--user-data-dir=/tmp/playwright_chromiumdev_profile-abc123'];
test('one exact local profile, headless and pipe launch are mandatory',()=>{assert.equal(validateBrowserLaunch(args),true);for(let i=0;i<args.length;i++)assert.throws(()=>validateBrowserLaunch(args.filter((_x,n)=>n!==i)));assert.throws(()=>validateBrowserLaunch([...args,args[3]]));});
test('security bypass, URLs, proxy, arbitrary profile and unknown flags reject',()=>{for(const x of ['--no-sandbox','--disable-web-security','--remote-debugging-port=9222','http://localhost/#token=secret','--proxy-server=http://localhost','--user-data-dir=/home/user/profile','--unknown-flag'])assert.throws(()=>validateBrowserLaunch([...args,x]));});
