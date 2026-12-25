#!/usr/bin/env python3
"""Real ordinary Windows native consumer of the preceding actual Graph Build.

No new musical material. All bundles are exact copies of the previous actual
fixture outputs. Independent Linux oracle parity is checked in a separate job.
"""
import argparse
import base64
import json
import os
from pathlib import Path
import shutil
import subprocess
import wave

from check_sme_graph_build_common import ROUTE
from check_sme_graph_windows_save import call, id_of
from check_sme_graph_read_process import successful
from check_sme_web_draft_process import inventory, receipt, require, sha

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bin-dir",type=Path,required=True)
    p.add_argument("--build-dir",type=Path,required=True)
    p.add_argument("--work-dir",type=Path,required=True)
    args=p.parse_args()
    require(os.name=="nt","native Windows required")
    work=args.work_dir.resolve();work.mkdir(parents=True,exist_ok=False)
    cwd=work/"无关 CWD";cwd.mkdir()
    bins=args.bin_dir.resolve()
    cli=bins/"sme-author-graph-project-v3.exe"
    host=bins/"sme-scene-graph-project-v3.exe"
    fault_cli=bins/"sme-scene-graph-windows-host-fault-probe.exe"
    hashes={str(x):sha(x) for x in (cli,host,fault_cli)}
    build_root=args.build_dir.resolve()
    reference=json.loads((build_root/"result.json").read_text(encoding="utf-8"))
    require(reference["status"]=="PASS" and reference["expected_route"]==ROUTE,"missing actual Build provenance")
    original={label:build_root/"私有 projects"/("build "+label) for label in ("A","B")}
    original_inventory={label:inventory(root) for label,root in original.items()}
    require(all(original_inventory[x]==reference["builds"][x]["inventory"] for x in original),"actual Build changed before consumption")
    moved=work/"迁移 bundle";moved.mkdir()
    sources={}
    for label,path in original.items():
        target=moved/label;shutil.copytree(path,target)
        require(inventory(target)==original_inventory[label],"relocation changed bundle")
        sources[label]=target
    private=work/"私有 host"
    provision=successful(call(cli,cwd,"host-provision","provision-private-root",output=private,opt_in=True),"host-provision")
    require(provision["provisioned"],"host private root not provisioned")
    cases=["provision"]
    def run(case,source,target,exe=host,opt_in=True,extra=()):
        argv=[str(exe),"--bundle",str(source),"--output-dir",str(target)]
        if opt_in:argv+=["--windows-private-output","v1"]
        argv+=list(extra)
        r=subprocess.run(argv,cwd=cwd,shell=False,stdin=subprocess.DEVNULL,capture_output=True,timeout=185)
        receipt(case=case,argv=argv,cwd=str(cwd),exit_code=r.returncode,
                stdout_b64=base64.b64encode(r.stdout).decode("ascii"),
                stderr_b64=base64.b64encode(r.stderr).decode("ascii"))
        cases.append(case)
        return r
    def unchanged():
        require(all(inventory(original[k])==original_inventory[k] and inventory(sources[k])==original_inventory[k] for k in sources)
                and all(sha(Path(k))==v for k,v in hashes.items()) and not any(cwd.iterdir()),"protected Build or relocated bundle changed")
    def read_receipt(target,result,source,expect_pass):
        report=json.loads((target/"report.json").read_text(encoding="utf-8"))
        manifest=json.loads((target/"artifacts.json").read_text(encoding="utf-8"))
        items=inventory(target)
        expected="passed" if expect_pass else "failed"
        require(report["result"]==manifest["result"]==expected==result,"runtime and manifest disagree")
        listed=manifest["files"]
        require(set(items)=={x["name"] for x in listed}|{"artifacts.json"} and
                len({x["name"] for x in listed})==len(listed),"artifact inventory mismatch")
        for item in listed:
            actual=items[item["name"]]
            require(actual=={"kind":"file","bytes":item["bytes"],"sha256":item["sha256"]},"artifact hash or size mismatch")
        require(manifest["listed_bytes"]==sum(x["bytes"] for x in listed) and
                sum(x["bytes"] for x in items.values())<=manifest["output_budget_bytes"],"aggregate output cap violated")
        expected_copies={"script.json":"scene-script.json","bundle-manifest.json":"manifest.json",
                         "scene-policy.json":"scene-policy.json","preview-provenance.json":"preview-provenance.json"}
        for out,inp in expected_copies.items():
            require(sha(target/out)==sha(source/inp),"startup sidecar not bound")
        if expect_pass:
            require("output.wav" in items and report["output_sha256"]==sha(target/"output.wav") and
                    "diagnostic.wav" not in items and report["bank_sha256"]==sha(source/"bank.smebank"),"successful PCM not bound")
            require(report["worker_started"] and report["worker_joined"] and report["session_closed"] and
                    report["provider_destroyed"] and report["shutdown_resources_observed"] and
                    report["shutdown_live_instances"]==report["shutdown_sample_leases"]==report["host_completion_dropped"]==0 and
                    report["host_completion_observation_complete"] and report["same_bank"] and report["same_session"],
                    "real worker/session/provider custody not closed")
            require(len(report["transitions"])==3 and len(report["stages"])==4 and
                    [t["edge_id"] for t in report["transitions"]]==report["route_edge_ids"] and
                    [t["onset_frame"] for t in report["transitions"]]==[96384,192384,288384],
                    "actual route receipt or timing diverged")
            with wave.open(str(target/"output.wav"),"rb") as wav:
                require((wav.getnchannels(),wav.getsampwidth(),wav.getframerate(),wav.getnframes())==(2,2,48000,report["rendered_frames"]),"actual WAV shape mismatch")
        else:
            require("output.wav" not in items and report["output_sha256"] is None and report["error_name"],
                    "failed diagnostic is advertised as successful audio")
        return report,items
    def reject(r,reason,terminal=None,code=1):
        stderr=r.stderr.decode("utf-8",errors="strict")
        require(r.returncode==code and not r.stdout and reason in stderr,f"unexpected rejection {stderr!r}")
        if terminal:
            require(all(x in stderr for x in terminal),f"incorrect runtime/publication terminal: {stderr}")
    def staged():
        return {str(x):id_of(x) for x in private.glob(".sme-private-*")}
    output={label:private/("render "+label) for label in sources}
    reports={};outputs={}
    for label in ("A","B"):
        r=run("runtime-"+label,sources[label],output[label])
        require(r.returncode==0 and not r.stderr and b"windows_runtime=passed windows_custody=closed windows_publication=published" in r.stdout,"native runtime did not report terminal success")
        reports[label],outputs[label]=read_receipt(output[label],"passed",sources[label],True)
    require(reports["A"]["output_sha256"]!=reports["B"]["output_sha256"] and reports["A"]["route_edge_ids"]==reports["B"]["route_edge_ids"],"gain variant lost")
    ids={label:id_of(path) for label,path in output.items()}
    def originals():
        unchanged()
        require(all(id_of(output[x])==ids[x] and inventory(output[x])==outputs[x] for x in output),"successful published output changed")
    originals()
    # A real rejected, semantic Bank failure with the five nominal files still
    # present. It keeps diagnostic report/artifacts, never usable output.wav.
    bad=work/"bad bundle";shutil.copytree(sources["A"],bad)
    file=bad/"bank.smebank";payload=bytearray(file.read_bytes());payload[-1]^=1;file.write_bytes(payload)
    bad_inventory=inventory(bad)
    diagnostic=private/"diagnostic only"
    r=run("runtime-semantic-failure",bad,diagnostic)
    reject(r,"PayloadMismatch",["windows_runtime=failed","windows_custody=none","windows_publication=published","publication_attempted=true"])
    failure,failed_items=read_receipt(diagnostic,"failed",bad,False)
    require(not failure["worker_started"] and failure["rendered_frames"]==0 and inventory(bad)==bad_inventory,"failed Bank started playback or changed input")
    originals()
    # Runtime succeeds, but new B cannot replace existing A. The staged
    # candidate remains quarantine evidence; an exit1 cannot advertise it.
    before=staged()
    r=run("runtime-collision",sources["B"],output["A"])
    reject(r,"PrivateRenameRejected",["windows_runtime=passed","windows_custody=closed","windows_publication=rejected","publication_attempted=true"])
    extra=set(staged())-set(before);require(len(extra)==1,"collision did not retain real candidate")
    report,_=read_receipt(Path(next(iter(extra)))/"payload","passed",sources["B"],True)
    require(report["output_sha256"]==reports["B"]["output_sha256"],"collision candidate not actual B")
    originals()
    for fault,status,reason,visible in [
        ("reserve","rejected","InjectedReserveFailure",False),
        ("before_publish","rejected","InjectedBeforePublishFailure",False),
        ("after_publish_verify","unknown","InjectedAfterPublishVerificationFailure",True)]:
        before=staged();target=private/("fault "+fault)
        r=run("runtime-"+fault,sources["B"],target,exe=fault_cli,extra=("--test-publication-fault",fault))
        reject(r,reason,["windows_runtime=passed","windows_custody=closed","windows_publication="+status,"publication_attempted=true"])
        extra=set(staged())-set(before);require(target.exists()==visible,"incorrect terminal visibility")
        if fault=="reserve":require(not extra,"reserve left stage")
        else:
            require(len(extra)==1,"missing quarantine container")
            payload_path=Path(next(iter(extra)))/"payload"
            require(payload_path.exists()!=visible,"unexpected payload after rename")
            report,_=read_receipt(target if visible else payload_path,"passed",sources["B"],True)
            require(report["output_sha256"]==reports["B"]["output_sha256"],"fault candidate is not real B")
        originals()
    ordinary=work/"ordinary output";ordinary.mkdir()
    missing=work/"missing bundle";shutil.copytree(sources["A"],missing)
    # Test-owned copy only; original exact media and bundles remain unchanged.
    (missing/"scene-policy.json").rename(work/"omitted policy.json")
    extra_bundle=work/"extra bundle";shutil.copytree(sources["A"],extra_bundle);(extra_bundle/"extra.txt").write_text("fixture")
    hard=work/"hardlink bundle";shutil.copytree(sources["A"],hard);os.link(hard/"bank.smebank",work/"hardlink bank.smebank")
    linked=work/"linked source";linked.symlink_to(sources["A"],target_is_directory=True)
    dest_link=work/"linked dest";dest_link.symlink_to(private,target_is_directory=True)
    for case,source,target,optin,reason in [
        ("runtime-unopted",sources["A"],private/"unopted",False,"UnsupportedWindowsPublication"),
        ("runtime-ordinary-parent",sources["A"],ordinary/"denied",True,"UnsupportedWindowsPublication"),
        ("runtime-inside-source",sources["A"],sources["A"]/"denied",True,"OutputInsideProject"),
        ("runtime-missing",missing,private/"missing denied",True,"IncompleteBundle"),
        ("runtime-extra",extra_bundle,private/"extra denied",True,"UnexpectedBundleEntry"),
        ("runtime-hardlink",hard,private/"hardlink denied",True,"UnsafeWindowsSourceEntry"),
        ("runtime-source-link",linked,private/"source link denied",True,"UnsafeWindowsDirectory"),
        ("runtime-dest-link",sources["A"],dest_link/"dest link denied",True,"UnsafeWindowsDirectory")]:
        before=staged()
        r=run(case,source,target,opt_in=optin)
        reject(r,reason,["windows_runtime=not_run","windows_custody=none","publication_attempted=false"] if optin else None)
        require(not target.exists() and staged()==before,"preflight failure wrote output")
        originals()
    # The new capture explicitly denies write sharing. An already acquired
    # write-capable handle on an otherwise valid input must prevent admission.
    # It is opened only against our test-owned copy and never written.
    before=staged();target=private/"preexisting writer denied"
    with (sources["A"]/"bank.smebank").open("r+b"):
        r=run("runtime-preexisting-writer",sources["A"],target)
        reject(r,"UnsafeWindowsSourceEntry",["windows_runtime=not_run","windows_custody=none","publication_attempted=false"])
    require(not target.exists() and staged()==before,"write-share failure wrote output")
    originals()
    target=private/"production fault denied"
    r=run("runtime-production-fault-denied",sources["A"],target,extra=("--test-publication-fault","after_publish_verify"))
    reject(r,"",code=2);require(not target.exists(),"production fault flag wrote output")
    originals()
    summary={"status":"PASS","cases":cases,"expected_route":ROUTE,
             "wav_sha256":[reports[x]["output_sha256"] for x in ("A","B")],
             "executed_edges":reports["A"]["route_edge_ids"],"onsets":[t["onset_frame"] for t in reports["A"]["transitions"]],
             "worker_joined":True,"resources_retired":True,"known_failure_diagnostic":failure["error_name"],
             "failed_output_has_playable_wav":False,"unknown_visible_exact":True,"original_bundles_unchanged":True,
             "input_bundle_sha256":[original_inventory[x]["bank.smebank"]["sha256"] for x in ("A","B")],
             "binary_sha256":hashes}
    (work/"result.json").write_text(json.dumps(summary,indent=2),encoding="utf-8")
    receipt(**summary)
if __name__=="__main__":main()
