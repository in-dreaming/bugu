#!/usr/bin/env python3
"""Compare only exact artifact metadata from independent native Graph processes.

No media copied between jobs. Matching complete five-file inventories assert
byte identity via SHA-256, not actual native Windows playback. The Linux host
and oracle execute the matching bundle; Windows-native runner is still out of scope.
"""
import argparse
import json
from pathlib import Path
from check_sme_graph_build_common import FILES, ROUTE
from check_sme_web_draft_process import require, receipt

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--linux",type=Path,required=True)
    p.add_argument("--windows-debug",type=Path,required=True)
    p.add_argument("--windows-release-safe",type=Path,required=True)
    args=p.parse_args()
    records={}
    for name,path in [("linux",args.linux),("windows-debug",args.windows_debug),
                      ("windows-release-safe",args.windows_release_safe)]:
        # Only the independent fixture test summary is consumed, never an
        # executable, archive program or arbitrary checkout-supplied path.
        result=json.loads(path.read_text(encoding="utf-8"))
        require(result["status"]=="PASS" and result["expected_route"]==ROUTE,
                f"{name} fixture was not qualified")
        require(set(result["builds"])=={"default","A","B"},f"{name} missing builds")
        for build in result["builds"].values():
            require(set(build["inventory"])==set(FILES),f"{name} incomplete bundle")
            for filename,field in FILES.items():
                require(build["inventory"][filename]["sha256"]==build["summary"][field],
                        f"{name} unbound output {filename}")
        records[name]=result
    linux=records["linux"]
    require(linux["oracle_mismatches"]==[0,0] and all(x>0 for x in linux["oracle_samples"]) and
            linux["resources_retired"] and linux["worker_joined"] and
            len(linux["causal_gain_windows"])==len(ROUTE) and len(linux["onsets"])==len(ROUTE)-1,
            "independent host/oracle or causal witness missing")
    for name in ["windows-debug","windows-release-safe"]:
        case=records[name]
        require(case["actual_build_unknown_visible_exact"] and case["source_unchanged"],
                f"{name} incomplete native publication closure")
        for build in ["default","A","B"]:
            for filename in FILES:
                expected=linux["builds"][build]["inventory"][filename]
                actual=case["builds"][build]["inventory"][filename]
                require(actual==expected,f"{name} {build} {filename}: {actual} != {expected}")
            require(case["builds"][build]["summary"]==linux["builds"][build]["summary"],
                    f"{name} {build}: full native Build summary diverged")
        require(case["gain_saved_project_sha256"]==linux["gain_saved_project_sha256"],
                f"{name} gain edit source diverged")
    receipt(status="PASS",profile="ordinary graph native build cross-platform parity",
            build_count=3,windows_configurations=2,matching_file_comparisons=30,
            linux_host_oracle_samples=linux["oracle_samples"],linux_host_mismatches=linux["oracle_mismatches"],
            causal_gain_windows=linux["causal_gain_windows"],onsets=linux["onsets"],
            windows_native_host=False,release_qualified=False)
if __name__=="__main__":main()
