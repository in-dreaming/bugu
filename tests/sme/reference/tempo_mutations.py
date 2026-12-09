#!/usr/bin/env python3
"""Run isolated compiler/clock mutations against the real TASK-007 tests.
Production source files are never edited. A non-compiling mutant is NOT a kill.
Usage: tempo_mutations.py --zig /path/to/zig --global-cache-dir /path/to/cache
"""
from pathlib import Path
import argparse, hashlib, json, subprocess
ROOT=Path(__file__).resolve().parents[3]
OUT=ROOT/'zig-out/sme-validation/TASK-007/mutations'
def graph(compiler_path,clock_path):
    modules=[
      ('root','tests/sme/tempo_clock_test.zig',['sme-tempo','sme-clock','sme-bank','sme-tempo-fixture','sme-compiler']),
      ('sme-tempo',compiler_path,['sme-bank','sme-clock','sme-compiler']),
      ('sme-clock',clock_path,['sme-bank']),
      ('sme-bank','src/assets/music_bank.zig',['music','sme-channels']),
      ('sme-compiler','tools/sme_compiler/schema.zig',['sme-bank']),
      ('sme-tempo-fixture','tests/fixtures/sme/tempo-clock/fixture.zig',[]),
      ('music','src/music/api.zig',['sme-bank','sme-trace','sme-clock']),
      ('sme-trace','src/music/trace.zig',['music']),
      ('sme-channels','src/mixer/channel_layout.zig',[])]
    args=[]
    for name,path,deps in modules:
        args+=['-ODebug']
        for dep in deps: args+=['--dep',dep]
        args+=[f'-M{name}={path}']
    return args

def once(text,old,new):
    if text.count(old)!=1: raise RuntimeError('mutation seam changed: '+old[:80])
    return text.replace(old,new)

def run():
    parser=argparse.ArgumentParser();parser.add_argument('--zig',required=True);parser.add_argument('--global-cache-dir',required=True);args=parser.parse_args()
    OUT.mkdir(parents=True,exist_ok=True)
    cp='tools/sme_compiler/tempo.zig';kp='src/music/clock.zig';compiler=(ROOT/cp).read_text();clock=(ROOT/kp).read_text()
    duration='return Rational.init(@as(u256, 48_000) * 120_000 * (region.end_tick - region.start_tick), @as(u256, ppq) * (region.start_milli_bpm + region.end_milli_bpm));'
    wrong_duration='''if (region.start_milli_bpm != region.end_milli_bpm) {
        const b0: f64 = @floatFromInt(region.start_milli_bpm);
        const b1: f64 = @floatFromInt(region.end_milli_bpm);
        const quarters = @as(f64, @floatFromInt(region.end_tick - region.start_tick)) / @as(f64, @floatFromInt(ppq));
        const wrong_ticks_linear = 48_000.0 * 60_000.0 * quarters * @log(b1 / b0) / (b1 - b0);
        return Rational.init(@intFromFloat(@round(wrong_ticks_linear * 1_000_000.0)), 1_000_000);
    }
    '''+duration
    wrong_unit=once(compiler,'const unit = @as(u64, source.header.ppq) * 4 / meter.denominator;','const unit = @as(u64, source.header.ppq);')
    wrong_round=once(clock,'.rational => roundRational(@as(u512, q.origin_numerator) + @as(u512, delta) * q.step_numerator, q.denominator),','.rational => try add(try roundRational(q.origin_numerator, q.denominator), try mul(delta, try roundRational(q.step_numerator, q.denominator))),')
    mutations=[('ticks-linear-ramp',once(compiler,duration,wrong_duration),clock,'tempo seconds-linear'),('wrong-meter-denominator',wrong_unit,clock,'tempo compound'),('per-tick-rounding',compiler,wrong_round,'tempo ties-even')]
    results=[]
    for name,c,k,filter_ in mutations:
        cpath=OUT/(name+'-tempo.zig');kpath=OUT/(name+'-clock.zig');cpath.write_text(c);kpath.write_text(k)
        command=[args.zig,'test']+graph(str(cpath.relative_to(ROOT)),str(kpath.relative_to(ROOT)))+['--global-cache-dir',args.global_cache_dir,'--test-filter',filter_]
        result=subprocess.run(command,cwd=ROOT,text=True,stdout=subprocess.PIPE,stderr=subprocess.STDOUT)
        log=result.stdout.replace(str(ROOT),'<repo>').replace(str(Path(args.zig).parent),'<toolchain>')
        (OUT/(name+'.log')).write_text(log)
        killed=result.returncode!=0 and ('FAIL (' in log or 'FAIL\n' in log) and 'compilation errors' not in log
        results.append(dict(name=name,killed=killed,exit_code=result.returncode,test_filter=filter_,compiler_sha256=hashlib.sha256(c.encode()).hexdigest(),clock_sha256=hashlib.sha256(k.encode()).hexdigest()))
        print(f'{name}: {"KILLED" if killed else "FAILED TO KILL"}',flush=True)
    (OUT/'results.json').write_text(json.dumps(results,indent=2)+'\n')
    if not all(r['killed'] for r in results): raise SystemExit(1)
if __name__=='__main__':run()
