/** Select an admissible test candidate from native graph facts. This is not a
 * source editor or route authority: the real native command must still accept it.
 */
export function retarget(session){
 const d=session.draft;if(d.schema!=='bugu.sme.web-draft/v3')throw Error('Expected a native V3 graph fixture.');
 const candidates=[];
 for(const edge of d.edges)for(const from of d.states.map(s=>s.id))for(const to of d.states.map(s=>s.id)){
  if(from===to||(from===edge.from&&to===edge.to)||d.edges.some(e=>e.id!==edge.id&&e.from===from&&e.to===to))continue;
  const edges=d.edges.map(e=>e.id===edge.id?{...e,from,to}:e),reached=new Set([d.initial_state]);let changed=true;
  while(changed){changed=false;for(const e of edges)if(reached.has(e.from)&&!reached.has(e.to)){reached.add(e.to);changed=true;}}
  if(reached.size!==d.states.length)continue;
  // Prefer the previously qualified authored fixture branch when it exists;
  // all other topologies use the same generic reachability-filtered enumeration.
  const proven=edge.from==='siege'&&edge.to==='aftermath'&&from==='dawn'&&to==='aftermath';
  candidates.push({priority:proven?0:to===edge.to&&from===d.initial_state?1:to===edge.to?2:3,edge,from,to});
 }
 candidates.sort((a,b)=>a.priority-b.priority);const c=candidates[0];if(!c)throw Error('The native V3 fixture has no legal existing-edge retarget.');
 return {type:'retarget',edgeId:c.edge.id,expectedFrom:c.edge.from,expectedTo:c.edge.to,newFrom:c.from,newTo:c.to,expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256};
}
