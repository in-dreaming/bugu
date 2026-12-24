#!/usr/bin/env python3
"""Generate a saved Graph V3 witness on Linux; replay it read-only on each OS.

The saved fixture is a byte-exact compact inventory from actual public init/save
(and not a runtime ZIP). Audio file entries reference exact repeats of an
existing CC0 analytic single-tone WAV fixture; no new musical material is made.
"""
import argparse
import base64
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import wave
from check_sme_web_draft_process import inventory, receipt, require, run, sha

ROOT = Path(__file__).resolve().parents[1]
MEDIA = ROOT / "tests/fixtures/sme/media-pipeline/mono.wav"
MEDIA_SHA = "0395d92e3ee5624d8f230989074fedb7052cd6293d716d70cd27378312677b24"
FIXTURE = ROOT / "tests/fixtures/sme/graph-v3-read-only.json"
FIXTURE_SHA = "5e4a64a6e4e08a7ddc6cb80749caaca319899aa1fa95cb7b17518fd575df5543"


def hash_bytes(data):
    return hashlib.sha256(data).hexdigest()


def fixture_media():
    require(sha(MEDIA) == MEDIA_SHA, "original analytic WAV identity mismatch")
    with wave.open(str(MEDIA), "rb") as wav:
        require((wav.getnchannels(), wav.getsampwidth(), wav.getframerate(), wav.getnframes()) ==
                (1, 2, 48000, 2400), "unexpected analytic WAV layout")
        data = wav.readframes(2400)
    # Existing complete PCM samples, repeated to the prior fixture's exact
    # 384000-frame loop. The source is retained unchanged.
    out = io.BytesIO()
    with wave.open(out, "wb") as wav:
        wav.setparams((1, 2, 48000, 384000, "NONE", "not compressed"))
        wav.writeframes(data * 160)
    return out.getvalue()


def plan_for(snapshot, action):
    action = {"operation": action["operation"],
              "expected_revision": snapshot["document_revision"],
              "expected_source_sha256": snapshot["draft_sha256"],
              **{k: v for k, v in action.items() if k != "operation"}}
    return {"schema": "bugu.sme.scene-edit/v3",
            "expected_project_sha256": snapshot["base_project_sha256"],
            "expected_policy_sha256": snapshot["policy_sha256"],
            "expected_provenance_sha256": snapshot["authority_sha256"],
            "expected_revision": snapshot["saved_revision"], "actions": [action]}


def json_bytes(value):
    return json.dumps(value, ensure_ascii=True, separators=(",", ":")).encode("utf-8")


def invoke(exe, cwd, name, operation, project, plan=None, extra=()):
    argv = [exe, "--operation", operation, "--project", project]
    if plan is not None:
        argv += ["--plan", plan]
    return run(name, argv + list(extra), cwd)


def successful(result, label):
    require(result.returncode == 0 and not result.stderr, f"{label} not successful")
    return json.loads(result.stdout.decode("utf-8", errors="strict"))


def safe_rel(name):
    path = PurePosixPath(name)
    require(path.as_posix() == name and not path.is_absolute() and
            all(part not in ("", ".", "..") and ":" not in part and "\\" not in part for part in path.parts),
            f"unsafe fixture relative path {name!r}")
    return path


def prepare(bin_dir, work, manifest):
    require(os.name == "posix", "saved-project fixture preparation Linux only")
    # All these writes occur below a fresh harness-owned directory. Init/save
    # use the existing production publication path with its original checks.
    work.mkdir(parents=True, exist_ok=False)
    seed = bin_dir / "sme-graph-read-fixture-seed"
    exe = bin_dir / "sme-author-graph-project-v3"
    receipt(preparation="linux-production-init-and-save", seed_sha256=sha(seed), cli_sha256=sha(exe))
    seeded = run("seed-source-metadata", [seed], work)
    require(seeded.returncode == 0 and not seeded.stderr, "seed failed")
    root = work / "raw graph"
    paths = seeded.stdout.decode("utf-8", errors="strict").splitlines()
    require(len(paths) == 16 and len(set(paths)) == 16, "unexpected source paths")
    media = fixture_media()
    for name in paths:
        path = safe_rel(name)
        require(path.parts[0] == "audio" and len(path.parts) == 2, "unexpected audio path")
        (root / path).write_bytes(media)
    initialized = work / "initial saved"
    init = successful(invoke(exe,work,"production-init","init",root,
                              extra=("--policy","explicit-policy.json","--output-dir",initialized)), "init")
    first = successful(invoke(exe,work,"initial-read","read",initialized), "initial-read")
    require(first["document_revision"] == 1 and first["generation"] == 0, "initial revision invalid")
    plan = work / "retarget plan.json"
    plan.write_bytes(json_bytes(plan_for(first,{"operation":"retarget","retarget":{
        "edge":"edge-1","expected_from":"pursuit","expected_to":"siege","new_from":"dawn","new_to":"siege"}})))
    saved = work / "saved author"
    save = successful(invoke(exe,work,"production-save","save",initialized,plan,
                             extra=("--output-dir",saved)), "save")
    read = successful(invoke(exe,work,"saved-read","read",saved), "saved-read")
    require(read["document_revision"] == 2 and read["generation"] == 1 and not read["dirty"], "saved fixture revision invalid")
    require(any(e["id"]=="edge-1" and e["from"]=="dawn" and e["to"]=="siege" for e in read["edges"]), "saved retarget missing")
    inv = inventory(saved)
    files = {}
    dirs = []
    for name, entry in inv.items():
        if entry["kind"] == "directory":
            dirs.append(name)
            continue
        require(entry["kind"] == "file", "unexpected saved fixture link")
        data = (saved / safe_rel(name)).read_bytes()
        files[name] = {**entry, **({"media": True} if data == media else {"base64": base64.b64encode(data).decode("ascii")})}
    require(sum(v.get("media",False) for v in files.values()) == 16, "saved media count")
    require("markers/retained-empty" in dirs and ".sme-v3-history/journal.json" in files and
            "source-provenance-v3.json" in files, "saved authority or empty dirs missing")
    data = {"schema":"bugu.sme.graph-v3-read-fixture/v1", "media_source":str(MEDIA.relative_to(ROOT).as_posix()),
            "media_source_sha256": MEDIA_SHA, "repeat_count":160,"media_sha256":hash_bytes(media),
            "directories":sorted(dirs),"files":files,
            "saved_snapshot_sha256":hash_bytes(json_bytes(read)),
            "seed_source_sha256":sha(root / "project.toml"),
            "publication_receipts":{"init":init,"save":save},
            "source_description":"Existing Graph V3 metadata recipe + original licensed CC0 analytic fixture PCM repeated, init and save using native Linux public CLI"}
    # Caller must supply a new manifest; do not overwrite original receipts.
    with manifest.open("xb") as f:
        f.write((json.dumps(data,ensure_ascii=True,sort_keys=True,indent=2)+"\n").encode("utf-8"))
    receipt(status="PREPARED", manifest_sha256=sha(manifest), source_files=len(files), saved_revision=2, generation=1)


def restore(root, manifest):
    require(sha(manifest) == FIXTURE_SHA, "saved-project fixture manifest identity mismatch")
    fixture = json.loads(manifest.read_text(encoding="utf-8"))
    require(fixture["schema"]=="bugu.sme.graph-v3-read-fixture/v1" and
            fixture["media_source_sha256"]==MEDIA_SHA and fixture["repeat_count"]==160,"bad fixture manifest")
    media = fixture_media()
    require(hash_bytes(media)==fixture["media_sha256"],"media identity mismatch")
    root.mkdir()
    for name in sorted(fixture["directories"], key=lambda n:(len(PurePosixPath(n).parts),n)):
        (root / safe_rel(name)).mkdir(exist_ok=False)
    for name, meta in fixture["files"].items():
        data=media if meta.get("media") else base64.b64decode(meta["base64"],validate=True)
        require(len(data)==meta["bytes"] and hash_bytes(data)==meta["sha256"],f"fixture bytes mismatch {name}")
        (root / safe_rel(name)).write_bytes(data)
    actual=inventory(root)
    expected={**{name:{"kind":"directory"} for name in fixture["directories"]},
              **{name:{k:v for k,v in meta.items() if k in ("kind","bytes","sha256")} for name,meta in fixture["files"].items()}}
    require(actual==expected,"reconstructed saved inventory mismatch")
    return actual


def check(bin_dir, work, manifest):
    work.mkdir(parents=True,exist_ok=False)
    ext=".exe" if os.name=="nt" else ""
    exe=bin_dir / ("sme-author-graph-project-v3"+ext)
    binary_sha=sha(exe)
    project=work / "中文 saved author"
    before=restore(project,manifest)
    cwd=work / "无关 CWD"; cwd.mkdir()
    plans=work / "独立 plans"; plans.mkdir()
    receipt(schema="bugu.sme.graph-v3-native-read/v1",native_sha256=binary_sha,
            native_binary=str(exe),source_drive=project.drive,fixture_sha256=sha(manifest),fixture_inventory=before)
    def unchanged():
        require(inventory(project)==before and not any(cwd.iterdir()) and sha(exe)==binary_sha, "input or binary/cwd changed")
    first_result=invoke(exe,cwd,"read-native","read",str(project))
    first=successful(first_result,"read-native");unchanged()
    require(first["schema"]=="bugu.sme.web-draft/v3" and first["document_revision"]==2 and
            first["saved_revision"]==2 and first["generation"]==1 and not first["dirty"] and
            not first["published"] and first["validation_status"]=="not_run","saved projection invalid")
    require(first["base_project_sha256"]==sha(project/"project.toml") and
            first["authority_sha256"]==sha(project/"source-provenance-v3.json"),"authority/source binding incorrect")
    require(hash_bytes(json_bytes(first))==json.loads(manifest.read_text(encoding="utf-8"))["saved_snapshot_sha256"],"saved projection differs from Linux publication")
    second_result=invoke(exe,cwd,"read-forward","read",project.as_posix())
    successful(second_result,"read-forward");unchanged()
    require(first_result.stdout==second_result.stdout,"separator output mismatch")
    plan=plans / "撤销 plan.json"
    body=plan_for(first,{"operation":"undo"});plan.write_bytes(json_bytes(body))
    stale=plans / "过期 plan.json";stale.write_bytes(json_bytes({**body,"expected_revision":1}))
    plan_before=inventory(plans)
    changed_result=invoke(exe,cwd,"apply-undo","apply",project,plan)
    changed=successful(changed_result,"apply-undo");unchanged()
    require(changed["document_revision"]==3 and changed["saved_revision"]==2 and changed["generation"]==1 and changed["dirty"] and
            not changed["published"] and changed["draft_sha256"]!=first["draft_sha256"] and changed["plan_sha256"]==sha(plan),
            "read-only replay edit did not affect projection")
    require(any(e["id"]=="edge-1" and e["from"]=="pursuit" and e["to"]=="siege" for e in changed["edges"]), "undo did not restore edge")
    preview_result=invoke(exe,cwd,"preview-undo","preview",project.as_posix(),plan.as_posix())
    successful(preview_result,"preview-undo");unchanged()
    require(changed_result.stdout==preview_result.stdout and inventory(plans)==plan_before,"preview or plan changed")
    def negative(name,op,root,p=None,error=None,extra=()):
        res=invoke(exe,cwd,name,op,root,p,extra);unchanged()
        require(res.returncode==1 and not res.stdout, f"{name}: not rejected")
        err=res.stderr.decode("utf-8",errors="strict")
        require(err.startswith("graph-project-v3.") and "published=false" in err and "allocator_leak=false" in err,
                f"{name}: incorrect diagnostic")
        if error: require(error in err, f"{name}: wrong diagnostic {err!r}")
    negative("stale-plan","apply",project,stale,"StaleRevision")
    negative("relative-project","read",project.name,error="AbsolutePathRequired")
    negative("traversal-plan","apply",project,str(plans)+os.sep+".."+os.sep+plans.name+os.sep+plan.name,"InvalidProjectPath")
    negative("ads-plan","apply",project,str(plan)+":hidden","InvalidProjectPath")
    # A separate real project-root link and external plan link.
    linked=work/"linked project";linked.symlink_to(project,target_is_directory=True)
    lp=work/"linked plan.json";lp.symlink_to(plan)
    negative("linked-root","read",linked)
    negative("linked-plan","apply",project,lp)
    # A copy with a substituted empty retained directory. Same name and target
    # content, but now a symlink; inventory must fail closed independently of
    # the external path parser. Never alter the original project.
    poisoned=work/"poisoned project";shutil.copytree(project,poisoned)
    empty=poisoned/"markers"/"retained-empty";empty.rmdir()
    empty.symlink_to(project/"markers"/"retained-empty",target_is_directory=True)
    poisoned_before=inventory(poisoned)
    negative("linked-inner-empty-directory","read",poisoned,error="UnsafeProjectEntry")
    require(inventory(poisoned)==poisoned_before,"negative altered isolated project")
    blocked=0
    if os.name=="nt":
        for op,extra in (("init",("--policy","explicit-policy.json")),("save",()),("build",())):
            destination=work/("blocked-"+op)
            negative("windows-publication-"+op,op,project,error="UnsupportedWindowsPublication",
                     extra=(*extra,"--output-dir",destination))
            require(not destination.exists(),"Windows write boundary broken")
            blocked+=1
    require(inventory(plans)==plan_before,"plans changed")
    receipt(status="PASS",actual_processes=11+blocked,positive=4,negative=7+blocked,
            read_stdout_sha256=hash_bytes(first_result.stdout),edited_stdout_sha256=hash_bytes(changed_result.stdout),
            input_inventory_unchanged=True,working_directory_empty=True,windows_publication_rejected=blocked)


def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument("--bin-dir",type=Path,required=True)
    p.add_argument("--work-dir",type=Path,required=True)
    p.add_argument("--manifest",type=Path,default=FIXTURE)
    p.add_argument("--prepare",action="store_true")
    args=p.parse_args()
    (prepare if args.prepare else check)(args.bin_dir.resolve(strict=True),args.work_dir.resolve(),args.manifest.resolve())


if __name__=="__main__":
    main()
