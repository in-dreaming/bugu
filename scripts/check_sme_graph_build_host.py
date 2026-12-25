#!/usr/bin/env python3
"""Actual Linux ordinary Graph Build, relocate, native runner, and independent PCM oracle.

The source is the previous exact saved public test fixture with existing analytic
PCM, not a reconstructed musical composition. A and B differ only by an actual
one-layer gain Save. Outputs are receipts, not a shipping or device gate.
"""
import argparse
import array
import base64
import json
import math
import os
from pathlib import Path
import sys
import subprocess
import shutil
import wave

from check_sme_graph_read_process import FIXTURE, restore, successful
from check_sme_graph_windows_save import call
from check_sme_graph_build_common import ROUTE, route_plan, gain_plan, check_bundle
from check_sme_web_draft_process import inventory, receipt, require, sha

def run(name, argv, cwd):
    # Match the native runner's declared wall budget rather than the
    # lightweight read-only CLI harness's 30-second timeout.
    result=subprocess.run([str(x) for x in argv],cwd=cwd,shell=False,stdin=subprocess.DEVNULL,
                          capture_output=True,timeout=185)
    receipt(case=name,argv=[str(x) for x in argv],cwd=str(cwd),exit_code=result.returncode,
            stdout_b64=base64.b64encode(result.stdout).decode("ascii"),
            stderr_b64=base64.b64encode(result.stderr).decode("ascii"))
    return result

def samples(path):
    with wave.open(str(path),"rb") as wav:
        require((wav.getnchannels(),wav.getsampwidth(),wav.getframerate())==(2,2,48000),
                "runtime WAV format mismatch")
        result=array.array("h")
        result.frombytes(wav.readframes(wav.getnframes()))
        if sys.byteorder!="little": result.byteswap()
    return result

def main():
    ap=argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--bin-dir",type=Path,required=True)
    ap.add_argument("--work-dir",type=Path,required=True)
    args=ap.parse_args()
    require(os.name=="posix","actual independent Linux host required")
    work=args.work_dir.resolve();work.mkdir(parents=True,exist_ok=False)
    bins=args.bin_dir.resolve()
    cli=bins/"sme-author-graph-project-v3"
    host=bins/"sme-scene-graph-project-v3"
    oracle=bins/"sme-scene-graph-oracle-v3"
    cwd=work/"unrelated CWD";cwd.mkdir()
    source=work/"exact saved graph";prior=restore(source,FIXTURE)
    actual=successful(call(cli,cwd,"linux-read","read",source),"linux-read")
    prefix=work/"compiler private output";prefix.mkdir(mode=0o700)
    relocated=work/"relocated runtime only";relocated.mkdir(mode=0o700)
    def build(name,project,revision,plan=None):
        target=prefix/name
        result=successful(call(cli,cwd,"linux-build-"+name,"build",project,plan,target),
                          "linux-build-"+name)
        items=check_bundle(target,result,project,revision,custom=plan is not None)
        # The independent runtime knows only the moved five-file bundle, not
        # the author's source, current working directory or compiler outputs.
        moved=relocated/name
        target.rename(moved)
        require(not target.exists() and inventory(moved)==items,"relocation changed bundle")
        return {"summary":result,"inventory":items},moved
    default,_=build("default",source,2)
    route_a=work/"route A.json";route_a.write_bytes(route_plan(actual))
    a,target_a=build("A",source,2,route_a)
    gain=work/"gain.json";gain.write_bytes(gain_plan(actual))
    saved=prefix/"gain saved"
    saved_receipt=successful(call(cli,cwd,"linux-gain-save","save",source,gain,saved),"gain-save")
    require(saved_receipt["final_revision"]==3 and saved_receipt["generation"]==2,"gain save revision")
    gain_inventory=inventory(saved)
    require({n:v for n,v in gain_inventory.items() if n.startswith("audio/")}==
            {n:v for n,v in prior.items() if n.startswith("audio/")},"gain save altered media")
    gain_read=successful(call(cli,cwd,"linux-gain-read","read",saved),"gain-read")
    route_b=work/"route B.json";route_b.write_bytes(route_plan(gain_read))
    b,target_b=build("B",saved,3,route_b)
    require(a["summary"]["bank_sha256"]!=b["summary"]["bank_sha256"],"gain edit lost in Bank")
    hashes={str(p):sha(p) for p in (cli,host,oracle,route_a,route_b,gain)}
    host_data={}
    for label,project,bundle,expected_gain in [("A",source,target_a,0),("B",saved,target_b,-12)]:
        output=work/("host output "+label)
        h=run("independent-host-"+label,[host,"--bundle",bundle,"--output-dir",output],cwd)
        require(h.returncode==0 and not h.stderr,"native host failed")
        oracle_path=work/("oracle "+label+".json")
        r=run("independent-oracle-"+label,[oracle,"--bundle",bundle,"--project",project,"--output-dir",output,
            "--report",oracle_path,"--expected-route",json.dumps(ROUTE),"--expected-layer","layer-0",
            "--expected-gain-db",str(expected_gain)],cwd)
        require(r.returncode==0 and not r.stderr,"independent oracle failed")
        e=json.loads(oracle_path.read_text(encoding="utf-8"))
        report=json.loads((output/"report.json").read_text(encoding="utf-8"))
        require(e["explicit_expected_route_verified"] and e["expected_route_author_ids"]==ROUTE and
                e["metrics"]["mismatched_samples"]==0 and e["metrics"]["compared_samples"]>0,
                "oracle failed route or PCM")
        require(report["worker_joined"] and report["session_closed"] and report["provider_destroyed"] and
                report["shutdown_resources_observed"] and report["shutdown_live_instances"]==0 and
                report["shutdown_sample_leases"]==0,"host failed resource retirement")
        host_data[label]={"report":report,"oracle":e,"pcm":output/"output.wav"}
    ra,rb=host_data["A"]["report"],host_data["B"]["report"]
    pa,pb=samples(host_data["A"]["pcm"]),samples(host_data["B"]["pcm"])
    require(len(pa)==len(pb) and ra["route_edge_ids"]==rb["route_edge_ids"] and
            ra["route_state_ids"]==rb["route_state_ids"],"A/B route/length divergence")
    require([x["onset_frame"] for x in ra["transitions"]]==[x["onset_frame"] for x in rb["transitions"]],
            "gain edit changed transition timing")
    causal=[]
    # Each state has one existing stem. Compare only stable oracle windows,
    # excluding overlap and startup; dawn alone was authored -12 dB.
    expected_ratio=10**(-12/20)
    for state,sa,sb in zip(ROUTE,ra["stages"],rb["stages"],strict=True):
        require(sa["compare_start_frame"]==sb["compare_start_frame"] and sa["compare_end_frame"]==sb["compare_end_frame"],
                "A/B comparison windows changed")
        lo=sa["compare_start_frame"]*2;hi=sa["compare_end_frame"]*2
        require(hi>lo,"empty stable window")
        xa=pa[lo:hi];xb=pb[lo:hi];require(len(xa)==hi-lo and len(xa)==len(xb),"invalid PCM window")
        sum_a=sum(x*x for x in xa);sum_b=sum(x*x for x in xb);require(sum_a>0,"silent A cannot prove edit")
        ratio=math.sqrt(sum_b/sum_a)
        expected=expected_ratio if state=="dawn" else 1.0
        require(abs(ratio-expected)<0.0005,"gain edit missing or leaked across state")
        if state!="dawn": require(xa==xb,"unmodified state's stable PCM changed")
        causal.append({"state":state,"start":lo//2,"end":hi//2,"rms_ratio":ratio,"expected_ratio":expected,
                       "bit_identical":xa==xb})
    require(inventory(source)==prior and inventory(saved)==gain_inventory and
            inventory(target_a)==a["inventory"] and inventory(target_b)==b["inventory"] and
            not any(cwd.iterdir()) and all(sha(Path(k))==v for k,v in hashes.items()),"source or runtime bundle mutated")
    # Existing POSIX failure behavior must remain intact. A real five-file
    # Bank mismatch can leave an empty output.wav, report and manifest; this
    # is diagnostic only and must never be counted as successful execution.
    bad=work/"bad bundle";shutil.copytree(target_a,bad)
    file=bad/"bank.smebank";payload=bytearray(file.read_bytes());payload[-1]^=1;file.write_bytes(payload)
    protected_bad=inventory(bad)
    diagnostic=work/"failed diagnostic"
    failed=run("linux-actual-failed-bank",[host,"--bundle",bad,"--output-dir",diagnostic],cwd)
    require(failed.returncode==1 and not failed.stdout and b"PayloadMismatch" in failed.stderr,"Linux failed Bank misclassified")
    failed_report=json.loads((diagnostic/"report.json").read_text(encoding="utf-8"))
    failed_artifacts=json.loads((diagnostic/"artifacts.json").read_text(encoding="utf-8"))
    require(failed_report["result"]==failed_artifacts["result"]=="failed" and failed_report["rendered_frames"]==0 and
            not failed_report["worker_started"] and failed_report["error_name"]=="PayloadMismatch" and
            inventory(bad)==protected_bad and inventory(target_a)==a["inventory"],"Linux failure evidence lost")
    require((diagnostic/"output.wav").exists(),"legacy failed diagnostic WAV unexpectedly removed")
    with wave.open(str(diagnostic/"output.wav"),"rb") as wav:
        require(wav.getnframes()==0,"pre-admission failure emitted PCM")
    summary={"status":"PASS","linux_failure_diagnostic":"PayloadMismatch","linux_failed_diagnostic_wav_frames":0,"builds":{"default":default,"A":a,"B":b},"expected_route":ROUTE,
             "gain_saved_project_sha256":sha(saved/"project.toml"),"causal_gain_windows":causal,
             "executed_edges":ra["route_edge_ids"],"onsets":[t["onset_frame"] for t in ra["transitions"]],
             "oracle_samples":[host_data[x]["oracle"]["metrics"]["compared_samples"] for x in ("A","B")],
             "oracle_mismatches":[host_data[x]["oracle"]["metrics"]["mismatched_samples"] for x in ("A","B")],
             "wav_sha256":[sha(host_data[x]["pcm"]) for x in ("A","B")],
             "worker_joined":True,"resources_retired":True}
    (work/"result.json").write_text(json.dumps(summary,indent=2),encoding="utf-8")
    receipt(**summary)
if __name__=="__main__":main()
