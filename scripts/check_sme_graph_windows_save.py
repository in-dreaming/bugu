#!/usr/bin/env python3
"""Actual opt-in ordinary Windows Graph Init/Save/Undo with private publication.

Exact prior Linux saved fixture, existing analytic PCM bytes. No musical
material is generated. Independent tree/identity assertions and raw process receipts.
"""
import argparse
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
from check_sme_graph_read_process import FIXTURE, restore, hash_bytes, json_bytes, plan_for, successful
from check_sme_web_draft_process import inventory, receipt, require, sha
from check_sme_graph_build_common import ROUTE, route_plan, gain_plan, check_bundle

FLAG = ("--windows-private-output", "v1")
AUTHORITY_FILES = {"author-spec.json", "source-provenance-v3.json"}

def call(exe, cwd, case, operation, project=None, plan=None, output=None, extra=(), opt_in=False):
    argv = [str(exe), "--operation", operation]
    if project is not None: argv += ["--project", str(project)]
    if plan is not None: argv += ["--plan", str(plan)]
    if output is not None: argv += ["--output-dir", str(output)]
    if opt_in: argv += FLAG
    argv += extra
    proc = subprocess.run(argv, cwd=cwd, shell=False, stdin=subprocess.DEVNULL,
                          capture_output=True, timeout=180)
    receipt(case=case, argv=argv, cwd=str(cwd), exit_code=proc.returncode,
            stdout_b64=base64.b64encode(proc.stdout).decode("ascii"),
            stderr_b64=base64.b64encode(proc.stderr).decode("ascii"))
    return proc

def reject(proc, reason, terminal=None, exact_reason=None):
    stderr=proc.stderr.decode("utf-8",errors="strict")
    require(proc.returncode == 1 and not proc.stdout and reason in stderr and
            "allocator_leak=false" in stderr, f"unexpected rejection: {stderr}")
    if terminal is not None:
        require(f"windows_terminal={terminal}" in stderr and
                f"published={'unknown' if terminal=='unknown' else 'false'}" in stderr,
                f"incorrect terminal {stderr}")
    if exact_reason: require(f"windows_reason={exact_reason}" in stderr, f"incorrect reason {stderr}")

def id_of(path):
    info=path.stat()
    return (info.st_dev,info.st_ino)

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bin-dir",type=Path,required=True)
    p.add_argument("--work-dir",type=Path,required=True)
    args=p.parse_args()
    require(os.name=="nt","actual native Windows required")
    work=args.work_dir.resolve();work.mkdir(parents=True,exist_ok=False)
    cli=args.bin_dir.resolve()/"sme-author-graph-project-v3.exe"
    fault_cli=args.bin_dir.resolve()/"sme-author-graph-windows-save-fault-probe.exe"
    cwd=work/"无关 CWD";cwd.mkdir()
    fixed=work/"previous Linux Graph";fixed_inventory=restore(fixed,FIXTURE)
    fixture=json.loads(FIXTURE.read_text(encoding="utf-8"))
    raw=work/"中文 raw source";raw.mkdir()
    # Invert only known saved-authority additions; retained source files/dirs
    # remain exact from the prior real Linux init/save fixture.
    for name in sorted(fixture["directories"],key=lambda x:(x.count("/"),x)):
        if name!=".sme-v3-history": (raw/name).mkdir()
    for name in fixture["files"]:
        if name.startswith(".sme-v3-history/") or name in AUTHORITY_FILES: continue
        data=(fixed/(".sme-v3-history/origin.toml" if name=="project.toml" else name)).read_bytes()
        (raw/name).write_bytes(data)
    require(sha(raw/"project.toml")==fixture["seed_source_sha256"],"raw original identity changed")
    raw_inventory=inventory(raw)
    private=work/"私有 projects"
    bin_hashes={str(x):sha(x) for x in (cli,fault_cli)}
    receipt(schema="bugu.sme.windows-ordinary-graph-save/v1",binary_sha256=bin_hashes,
            fixture_sha256=sha(FIXTURE),source_inventory=raw_inventory)
    cases=[]
    def ok(case,*a,**k):
        r=call(*a,case=case,**k)
        value=successful(r,case);cases.append(case);return value
    def unchanged():
        require(inventory(raw)==raw_inventory and inventory(fixed)==fixed_inventory and not any(cwd.iterdir()) and
                all(sha(Path(k))==v for k,v in bin_hashes.items()),"source, fixed fixture, CWD or binary changed")
    def staged():
        return {str(x):id_of(x) for x in private.glob(".sme-private-*")}
    def saved_unchanged():
        unchanged()
        require(inventory(initial)==initial_inventory and inventory(saved)==fixed_inventory and id_of(saved)==saved_id,
                "published project changed")
    provision=ok("provision",exe=cli,cwd=cwd,operation="provision-private-root",output=private,opt_in=True)
    require(provision=={"schema":"bugu.sme.windows-private-output-root/v1","provisioned":True},"provision receipt")
    private_id=id_of(private);require(not list(private.iterdir()),"private root initially nonempty")
    # Explicit fresh provisioning cannot overwrite or adopt an existing root.
    duplicate=call(cli,cwd,"provision-collision","provision-private-root",output=private,opt_in=True)
    reject(duplicate,"PrivateReserveFailed","unknown");cases.append("provision-collision")
    require(id_of(private)==private_id and not list(private.iterdir()),"provision collision changed root")
    initial=private/"initial saved"
    init=ok("actual-init",exe=cli,cwd=cwd,operation="init",project=raw,output=initial,
            extra=("--policy","explicit-policy.json"),opt_in=True)
    require(init==fixture["publication_receipts"]["init"],"actual Windows init receipt diverges from Linux")
    initial_inventory=inventory(initial);unchanged()
    first=ok("initial-read",exe=cli,cwd=cwd,operation="read",project=initial)
    require(first["document_revision"]==1 and first["generation"]==0 and not first["dirty"],"init replay")
    plan=work/"转场 plan.json"
    plan.write_bytes(json_bytes(plan_for(first,{"operation":"retarget","retarget":{
        "edge":"edge-1","expected_from":"pursuit","expected_to":"siege","new_from":"dawn","new_to":"siege"}})))
    plan_sha=sha(plan)
    saved=private/"saved edited"
    save=ok("actual-save",exe=cli,cwd=cwd,operation="save",project=initial,plan=plan,output=saved,opt_in=True)
    require(save==fixture["publication_receipts"]["save"],"actual Windows save receipt diverges from Linux")
    require(inventory(saved)==fixed_inventory,"actual Windows published tree differs from Linux fixture")
    saved_id=id_of(saved)
    read=ok("actual-save-read",exe=cli,cwd=cwd,operation="read",project=saved)
    require(hash_bytes(json_bytes(read))==fixture["saved_snapshot_sha256"] and sha(plan)==plan_sha,
            "actual saved graph snapshot or plan differs from Linux")
    saved_unchanged()
    undo=work/"撤销 plan.json";undo.write_bytes(json_bytes(plan_for(read,{"operation":"undo"})));undo_sha=sha(undo)
    undone=private/"undo saved"
    result=ok("actual-undo-save",exe=cli,cwd=cwd,operation="save",project=saved,plan=undo,output=undone,opt_in=True)
    require(result["project_published"] and result["final_revision"]==3 and result["generation"]==2,
            "undo save did not commit generation 2 revision 3")
    undo_inventory=inventory(undone)
    read_undo=ok("actual-undo-save-read",exe=cli,cwd=cwd,operation="read",project=undone)
    require(read_undo["document_revision"]==3 and read_undo["generation"]==2 and not read_undo["dirty"] and
            any(e["id"]=="edge-1" and e["from"]=="pursuit" for e in read_undo["edges"]),"undo saved replay")
    require(sha(undo)==undo_sha,"undo plan changed");saved_unchanged()
    # Actual distinct candidate targeting preexisting prior saved tree.
    before=staged()
    r=call(cli,cwd,"collision","save",saved,undo,saved,opt_in=True)
    reject(r,"WindowsPublicationRejected","rejected","PrivateRenameRejected");cases.append("collision")
    extra=set(staged())-set(before)
    require(len(extra)==1 and inventory(Path(next(iter(extra)))/"payload")==undo_inventory,
            "distinct rejected collision candidate not retained")
    saved_unchanged()
    for fault, terminal, reason, visible in [
        ("reserve","rejected","InjectedReserveFailure",False),
        ("before_publish","rejected","InjectedBeforePublishFailure",False),
        ("after_publish_verify","unknown","InjectedAfterPublishVerificationFailure",True)]:
        before=staged();target=private/("fault "+fault)
        r=call(fault_cli,cwd,fault,"save",saved,undo,target,
               extra=("--test-publication-fault",fault),opt_in=True)
        reject(r,"WindowsPublicationUnknown" if visible else "WindowsPublicationRejected",terminal,reason)
        cases.append(fault);extra=set(staged())-set(before)
        require(target.exists()==visible,"wrong terminal visibility")
        if fault=="reserve":require(not extra,"reserve left stage")
        else:
            require(len(extra)==1,"stage not retained")
            payload=Path(next(iter(extra)))/"payload"
            if visible:require(not payload.exists() and inventory(target)==undo_inventory,"actual unknown target missing/changed")
            else:require(inventory(payload)==undo_inventory,"pre-rename candidate wrong or lost")
        saved_unchanged()
    # The public executable never admits fault injection.
    target=private/"must not write"
    r=call(cli,cwd,"production-fault-denied","save",saved,undo,target,
           extra=("--test-publication-fault","after_publish_verify"),opt_in=True)
    reject(r,"InvalidArgument");cases.append("production-fault-denied")
    require(not target.exists(),"production fault injection wrote")
    # Existing unopted write routes stay denied. Ordinary destination
    # parent must not silently be treated as a private workspace.
    ordinary=work/"ordinary output";ordinary.mkdir()
    for case,operation,source,destination,optin,reason in [
        ("unopted-save","save",saved,private/"unopted",False,"UnsupportedWindowsPublication"),
        ("unopted-build","build",saved,private/"build",False,"UnsupportedWindowsPublication"),
        ("ordinary-parent-denied","save",saved,ordinary/"must not write",True,"UnsupportedWindowsPublication"),
        ("inside-source-denied","save",str(raw).upper(),raw/"markers/inside",True,"OutputInsideProject")]:
        r=call(cli,cwd,case,operation,source,None,destination,opt_in=optin)
        reject(r,reason);cases.append(case)
        require(not Path(destination).exists(),f"{case} wrote")
    saved_unchanged()
    # Real links in test-owned paths, including intermediate ancestor, and
    # real hardlink to an input WAV are never admitted to Windows publication.
    source_alias=work/"source alias";source_alias.symlink_to(saved,target_is_directory=True)
    dest_alias=work/"dest alias";dest_alias.symlink_to(private,target_is_directory=True)
    for case,project,output in [("source-link-denied",source_alias,private/"linked source"),
                                ("dest-link-denied",saved,dest_alias/"linked dest")]:
        r=call(cli,cwd,case,"save",project,None,output,opt_in=True)
        reject(r,"UnsafeWindowsDirectory");cases.append(case)
        require(not Path(output).exists(),f"{case} wrote")
    hard=work/"hardlink source";shutil.copytree(saved,hard)
    media=next((hard/"audio").glob("*.wav"))
    alias=work/"source hardlink.wav";os.link(media,alias)
    require(media.stat().st_nlink==2,"hardlink witness missing")
    r=call(cli,cwd,"hardlink-source-denied","save",hard,None,private/"linked file",opt_in=True)
    reject(r,"UnsafeWindowsSourceEntry");cases.append("hardlink-source-denied")
    require(not (private/"linked file").exists(),"hardlink source wrote")
    saved_unchanged();require(id_of(private)==private_id and sha(plan)==plan_sha and sha(undo)==undo_sha,"identity changed")
    require(inventory(undone)==undo_inventory,"undo output changed")

    # Actual newly saved source -> compile -> publish an ordinary bundle.
    # First exercise the existing default route, then independent explicit
    # route and gain-only saved A/B using the exact same existing media bytes.
    default_bundle=private/"default build"
    default=ok("build-default",exe=cli,cwd=cwd,operation="build",project=saved,output=default_bundle,opt_in=True)
    default_inventory=check_bundle(default_bundle,default,saved,2,custom=False)
    route_a=work/"明确 route A.json";route_a.write_bytes(route_plan(read));route_a_sha=sha(route_a)
    build_a=private/"build A"
    a=ok("build-route-A",exe=cli,cwd=cwd,operation="build",project=saved,plan=route_a,output=build_a,opt_in=True)
    bundle_a=check_bundle(build_a,a,saved,2)
    gain=work/"增益 plan.json";gain.write_bytes(gain_plan(read));gain_sha=sha(gain)
    gain_saved=private/"gain saved"
    result=ok("build-gain-save",exe=cli,cwd=cwd,operation="save",project=saved,plan=gain,output=gain_saved,opt_in=True)
    require(result["final_revision"]==3 and result["generation"]==2,"gain save did not publish new generation")
    gain_inventory=inventory(gain_saved)
    require({n:v for n,v in gain_inventory.items() if n.startswith("audio/")} ==
            {n:v for n,v in fixed_inventory.items() if n.startswith("audio/")},"gain edit changed media")
    gain_read=ok("build-gain-read",exe=cli,cwd=cwd,operation="read",project=gain_saved)
    require(gain_read["document_revision"]==3 and not gain_read["dirty"] and gain_read["generation"]==2,"gain saved replay")
    route_b=work/"明确 route B.json";route_b.write_bytes(route_plan(gain_read));route_b_sha=sha(route_b)
    build_b=private/"build B"
    b=ok("build-route-B",exe=cli,cwd=cwd,operation="build",project=gain_saved,plan=route_b,output=build_b,opt_in=True)
    bundle_b=check_bundle(build_b,b,gain_saved,3)
    require(a["bank_sha256"]!=b["bank_sha256"] and a["project_sha256"]!=b["project_sha256"],
            "gain edit did not reach compiled Bank")
    require(a["policy_sha256"]==b["policy_sha256"],"gain edit changed policy")
    a_id=id_of(build_a);b_id=id_of(build_b)
    def build_unchanged():
        saved_unchanged()
        require(inventory(undone)==undo_inventory and inventory(gain_saved)==gain_inventory and
                inventory(default_bundle)==default_inventory and inventory(build_a)==bundle_a and inventory(build_b)==bundle_b and
                id_of(build_a)==a_id and id_of(build_b)==b_id and sha(route_a)==route_a_sha and
                sha(gain)==gain_sha and sha(route_b)==route_b_sha,"Build changed an original authority or bundle")
    build_unchanged()
    # A distinct actual B candidate must never replace an existing A.
    before=staged()
    r=call(cli,cwd,"build-collision","build",gain_saved,route_b,build_a,opt_in=True)
    reject(r,"WindowsPublicationRejected","rejected","PrivateRenameRejected");cases.append("build-collision")
    extra=set(staged())-set(before)
    require(len(extra)==1 and inventory(Path(next(iter(extra)))/"payload")==bundle_b,
            "Build collision candidate wrong or lost")
    build_unchanged()
    for fault, terminal, reason, visible in [
        ("reserve","rejected","InjectedReserveFailure",False),
        ("before_publish","rejected","InjectedBeforePublishFailure",False),
        ("after_publish_verify","unknown","InjectedAfterPublishVerificationFailure",True)]:
        before=staged();target=private/("build fault "+fault)
        name="build-"+fault
        r=call(fault_cli,cwd,name,"build",gain_saved,route_b,target,
               extra=("--test-publication-fault",fault),opt_in=True)
        reject(r,"WindowsPublicationUnknown" if visible else "WindowsPublicationRejected",terminal,reason)
        cases.append(name);extra=set(staged())-set(before)
        require(target.exists()==visible,"wrong Build terminal visibility")
        if fault=="reserve": require(not extra,"Build reserve left stage")
        else:
            require(len(extra)==1,"Build stage not retained")
            payload=Path(next(iter(extra)))/"payload"
            if visible: require(not payload.exists() and inventory(target)==bundle_b,"actual unknown B target missing/changed")
            else: require(inventory(payload)==bundle_b,"pre-rename B candidate wrong or lost")
        build_unchanged()
    for case,source,plan_path,destination,reason in [
        ("build-ordinary-parent",saved,None,ordinary/"build","UnsupportedWindowsPublication"),
        ("build-inside-source",saved,None,saved/"markers/build","OutputInsideProject"),
        ("build-hardlink-source",hard,None,private/"hardlink build","UnsafeWindowsSourceEntry"),
        ("build-stale-plan",gain_saved,route_a,private/"stale build","StaleRevision"),
        ("build-source-link",source_alias,None,private/"link build","UnsafeWindowsDirectory"),
        ("build-dest-link",saved,None,dest_alias/"link build","UnsafeWindowsDirectory")]:
        before=staged()
        r=call(cli,cwd,case,"build",source,plan_path,destination,opt_in=True)
        reject(r,reason);cases.append(case)
        require(not destination.exists() and staged()==before,f"{case} wrote before admission")
    bad_route=work/"bad route.json"
    value=json.loads(route_a.read_text(encoding="utf-8"));value["route"]=["dawn","pursuit","siege"]
    bad_route.write_bytes(json_bytes(value));bad_sha=sha(bad_route)
    linked_plan=work/"linked plan.json";linked_plan.write_bytes(route_a.read_bytes())
    linked_plan_alias=work/"hard link plan.json";os.link(linked_plan,linked_plan_alias)
    require(linked_plan.stat().st_nlink==2,"actual plan link witness missing")
    for case,path,reason in [("build-invalid-route",bad_route,"MissingRouteEdge"),
                             ("build-hardlink-plan",linked_plan,"UnsafeWindowsSourceEntry")]:
        before=staged();target=private/case
        r=call(cli,cwd,case,"build",saved,path,target,opt_in=True)
        reject(r,reason);cases.append(case)
        require(not target.exists() and staged()==before,f"{case} wrote before admission")
    require(sha(bad_route)==bad_sha and sha(linked_plan)==route_a_sha,"negative plan changed")
    build_unchanged()
    summary={"status":"PASS","cases":cases,"actual_init_save_matches_linux":True,"prior_files":len(fixture["files"]),
             "prior_dirs":len(fixture["directories"]),"source_unchanged":True,"actual_undo_generation":2,
             "actual_undo_revision":3,"unknown_visible_exact":True,"graph_read_sha256":hash_bytes(json_bytes(read)),
             "undo_read_sha256":hash_bytes(json_bytes(read_undo)),
             "builds":{"default":{"summary":default,"inventory":default_inventory},
                       "A":{"summary":a,"inventory":bundle_a},"B":{"summary":b,"inventory":bundle_b}},
             "expected_route":ROUTE,"gain_saved_project_sha256":sha(gain_saved/"project.toml"),
             "actual_build_unknown_visible_exact":True}
    (work/"result.json").write_text(json.dumps(summary,indent=2),encoding="utf-8");receipt(**summary)
if __name__=="__main__":main()
