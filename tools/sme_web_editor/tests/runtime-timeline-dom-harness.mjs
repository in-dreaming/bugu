/** Production app/route/timeline in a real HTTP-backed DOM/VM, not a browser.
 * Uses actual server bootstrap, recovery, inspection and WAV bytes. No native calls.
 */
import assert from 'node:assert/strict';
import {createHash,randomUUID} from 'node:crypto';
import {harness,custom,append,texts} from './runtime-timeline-ui-harness.mjs';
const hash=b=>createHash('sha256').update(b).digest('hex');
const delay=ms=>new Promise(r=>setTimeout(r,ms));
async function until(check,label){const deadline=Date.now()+30000;while(Date.now()<deadline){if(check())return;await delay(20);}throw Error('DOM/HTTP timeout: '+label);}
const same=(a,b)=>assert.equal(JSON.stringify(a),JSON.stringify(b));
export async function qualifyTimelineUI(owner,s,expected,{repeat,custom:routeCustom}){
 const network=async(url,options={})=>fetch(owner.origin+url,{...options,headers:{...options.headers,'X-Bugu-Token':owner.token,...(options.method==='POST'?{Origin:owner.origin}:{})}});
 const h=await harness({network,token:owner.token,requestPrefix:'workflow-'+randomUUID()}),before=JSON.stringify(s);h.app.setSession(s);
 if(routeCustom){custom(h);for(const id of s.artifact.routeAudition.stateIds.slice(1))append(h,id);}
 assert.equal(h.element('inspect-runtime').disabled,false,texts(h.element('runtime-timeline-status')));const starts=h.posts().length;
 h.click('inspect-runtime');h.click('inspect-runtime');await until(()=>h.app.getTimeline(),'successful real inspection');same(h.app.getTimeline(),expected);assert.equal(h.posts().length-starts,1,'Repeated click admits one inspection');
 assert.equal(h.urls.length,0,'Inspection does not create audio/JSON URLs');assert.equal(h.anchors.length,0);assert.equal(h.element('audio-player').playCount,0);
 const reportText=texts(h.element('runtime-timeline-report'));assert.match(reportText,/保存的清理观察/);assert.match(reportText,/不是.*活动时段|没有推算/);
 const selected=repeat?4:expected.occurrences.length-1,occurrence=expected.occurrences[selected];
 if(repeat){assert.equal(occurrence.stateId,expected.occurrences[0].stateId);assert.notEqual(occurrence.requestId,expected.occurrences[0].requestId);}
 h.click('runtime-event-'+2*selected);h.click('focus-runtime-event');assert.equal(h.app.graphSelection().state,occurrence.stateId);assert.match(texts(h.element('runtime-timeline-report')),new RegExp('状态出现 #'+(selected+1)));assert.equal(h.urls.length,0,'Occurrence navigation never loads or autoplays');
 h.click('load-runtime-wav');await until(()=>h.app.isAudioCurrent(),'verified real WAV');const audio=h.element('audio-player');assert.equal(audio.playCount,0);assert.equal(audio.paused,true);assert.equal(h.blobs.length,1);
 const wav=Buffer.from(await h.blobs[0].arrayBuffer());assert.equal(hash(wav),expected.artifactSha256);assert.equal(wav.length,expected.artifactBytes);
 audio.duration=expected.renderedFrames/expected.sampleRate;audio.readyState=1;audio.emit('loadedmetadata');assert.equal(h.element('seek-runtime-event').disabled,false);audio.paused=false;h.click('seek-runtime-event');assert.equal(audio.currentTime,occurrence.entryFrame/48000);assert.equal(audio.paused,true);assert.equal(audio.playCount,0);assert.match(texts(h.element('runtime-timeline-seek-status')),/近似定位/);
 if(expected.transitions.length){h.click('runtime-event-1');h.click('focus-runtime-event');assert.equal(h.app.graphSelection().edge,expected.transitions[0].edgeId);h.click('seek-runtime-event');assert.equal(audio.currentTime,expected.transitions[0].onsetFrame/48000);assert.equal(audio.playCount,0);}
 h.click('runtime-event-'+(2*expected.occurrences.length-1));assert.equal(h.element('focus-runtime-event').disabled,true);h.click('seek-runtime-event');assert.equal(audio.currentTime,expected.requests.at(-1).effectiveFrame/48000);assert.equal(audio.playCount,0);
 h.click('download-runtime-timeline');assert.equal(h.blobs.length,2);same(JSON.parse(await h.blobs[1].text()),expected);h.click('download-runtime-wav');assert.equal(h.anchors.length,2);assert.equal(h.anchors[0].clicked,true);assert.equal(h.anchors[1].clicked,true);assert.equal(h.anchors[1].href,h.urls[0]);assert.match(h.anchors[0].download,/\.json$/);assert.match(h.anchors[1].download,/\.wav$/);
 const wavUrl=h.urls[0],jsonUrl=h.urls[1],oldSeek=h.element('seek-runtime-event'),oldDownloadCount=h.anchors.length,time=audio.currentTime;
 // Going away and back does not resurrect the old review, even at equal revision and route.
 h.change('route-audition-mode',routeCustom?'default':'custom');h.change('route-audition-mode',routeCustom?'custom':'default');if(routeCustom)for(const id of s.artifact.routeAudition.stateIds.slice(1))append(h,id);
 assert.equal(h.app.getTimeline(),null);assert.equal(h.element('runtime-timeline-report').hidden,true);assert.ok(h.revoked.includes(jsonUrl));assert.ok(h.revoked.includes(wavUrl));oldSeek.click();h.click('download-runtime-timeline');h.click('download-runtime-wav');assert.equal(h.anchors.length,oldDownloadCount);assert.equal(audio.playCount,0);assert.ok(audio.currentTime===time||audio.currentTime===0,'No stale event positioned audio');
 assert.equal(JSON.stringify(s),before,'Viewing/navigation must not mutate source/session');h.emitWindow('pagehide');
 return {scope:'actual HTTP-backed production DOM/VM, not browser',realInspectRequests:1,duplicateClickSuppressed:true,actualProjectionSha256:hash(Buffer.from(JSON.stringify(expected))),actualWavSha256:hash(wav),selectedOccurrence:selected,selectedState:occurrence.stateId,repeatedOccurrenceVerified:repeat,explicitSeekPaused:true,neverAutoplayed:true,stopPositionVerified:true,explicitJsonAndWavDownloadIntentsVerified:true,routeAwayBackInvalidation:true,revokedOldUrls:true,unchangedSession:true};
}
