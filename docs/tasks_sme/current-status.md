# SME v1 当前推进基线（2026-12-23）

**完整 release：NOT_QUALIFIED。** 本文及 [current-capabilities.json](current-capabilities.json) 是当前实现状态、能力边界和后续调度的入口；2026-10 的 setup、任务元数据及 dependencies.json 保留为原始规划/分配及审查历史，不再将其 TODO 解读为未实现，也不据源码存在改为 DONE。未重新分配 Owner/Reviewer，不修改历史正式验收状态。27 个 ID 不变；build fragments 028–033 只是构建/测试定位，不是新增 release epic。新证据必须按源码 commit/tree、环境/工具链、入口、输入/输出、结果和限制分别追加。

## 1. 基线恢复

以公开 delivery/sme-authored-editor-7453fb2 的精确提交 4eb8489584ea76d88b5a3d53e026ace1776afd35、tree 1298380c4642f2c8f3795a424e3c07d8c03273a4 建立清洁续作分支。此次连接的开发环境没有此前本地 checkout；未访问用户 Windows 机器。历史 6802b6c（Windows path/async-media fix）与 b52b946（Job Object 独立 probe）没有随公开分支发布，本次不可将它们或其测试结果冒充新 baseline 已集成。优先从既存备份恢复，并核验精确身份；若不可恢复，按旧修复范围重新实现、独立验证。不得为此降低安全检查。公开分支不导入历史恢复提交、原始日志或媒体。

## 2. 任务路线修订（2026-11-03 用户已批准 TS+Web）

此处是对旧 GPU-only authoring 计划的明确执行覆盖：

- **018**：使用 tools/sme_web_editor、原生 compiler/authoring API；不等待 027 的 GPU pin/IME 基础，不另起 GPU editor。保留原 graph/timeline/cue/fill/layer、validation、预览、Live tuning、hot reload、undo/redo、可操作性等产品目标；不把 saved WAV 试听当 Live 通过。
- **027**：旧 GPU editor-only prerequisite 不再排入 018 的关键路径。实际 Web 交互需验证焦点、键盘、取消/提交/重开；Unicode/IME 用真实预期支持的显示文本字段，不改变 ASCII author ID 语法。若 native debugger 后续选定，GPU 所需输入/渲染基础仍需单独资格化。
- **019**：观察协议、transport, candidate/plan, layer/bus/stream/generation, live/replay 及 nonblocking observer 等验收目标不改。调试器 frontend 未有新的明确选择；Web saved timeline 不代替 runtime live debugger。独立 GPU 依赖仅在选定 native debugger route 时适用。
- **024**：GPU author smoke 改为真实 Web 作者 workflow；独立 debugger smoke 按最终实现路线运行；027 的可适用交互 gate 继续保留。CI、设备、8 小时、replay、packaging、安全、完整能力与失败测试门槛均不降低。

旧 dependencies.json 图保留历史关系；实际调度以此覆盖与下列顺序为准。禁止继续以旧 GPU 依赖自动触发 GPU editor 开发；旧 performance throughput/cost 结论保持，不重新开启优化循环。

## 3. 证据口径

src/music/api.zig 明确 full_runtime=false、streaming_runtime=false、fill_runtime=false、save_restore=false；bounded resident/stream/fill/snapshot 类型存在。不更改这些 flags 来制造资格化。矩阵的 partial 表示真实源代码存在但完整产品 gate 未关闭；route_changed 不表示完成、unqualified 不表示没有实现。entry 是实际 build fragment 注册的定位，不是通过证明。每项独立验收目前 NOT_QUALIFIED。

历史证据（非本次重跑）：公布树 Linux Web 2106/2106、native authored 4/4；云端未发布 6802b6c Linux Web 2108/2108、native author 6/6、media pipeline 34/34、Windows 交叉链接；12-22 b52b946 抽查 Web 10/10。历史 Windows Chrome+WSL 合成播放通过不等价于原生 Windows 后端或扬声器。历史 Live 确有实际录制、新进程重放与拒绝负例，不等于当前候选所有组合。旧 003 52/52 无完整原始日志，独立 whole-bank gate 仍未闭；006 亦保留独立验收。固定 multi-tempo 4/4 历史 native PCM/时钟通过，不覆盖任意 meter/ramp。新证据记录见本文件后续附录。

## 4. P0 顺序及完成定义

1. 以当前源为准检查 27 个 task ID、source locator、注册入口和受限 profile，执行 scripts/check_sme_capabilities.py。它只是完整性检查，不执行引擎。
2. Clean clone smoke：固定 Git commit/tree、Zig 0.16.0、Node >=24.3、必要 submodule 精确 pin。Web: tools/sme_web_editor 下 npm run build、npm test。Native: 先准备符合原 hash 的实际 inputs（tools/sme/prepare_live_fixtures.py / --verify-only；不同 fixture 用规定生成器，不以替代波形绕过原 oracle），执行 zig build sme-bank-check，随后 sme-virtual-voice-check、sme-virtual-voice-occupancy-check、sme-voice-budget-trace-check、sme-runtime-optional-layer-lowlevel-check、sme-runtime-optional-layer-owner-check；每个入口独立保留 result；不能因缺工具/fixture 标为通过或修改测试期望。
3. 复用 TASK-020 owned-scene-cycle demo/oracle（4 states、16 stems、实际 6000-frame overlap）；确认 exact-candidate receipt 或重新执行。现有 cyclic JSON 不证明任意分支，且无有效 Fill/Stinger；不得仅改脚本标签。
4. 在同一 authored 素材增加实际 gameplay clear event 对照：无事件、clear A、clear B，A/B 跨不同音乐量化边界，只有提交事件时刻变化。不以 render frame 65536 的固定 overlay 请求冒充 game event。验证 accent 和 duck 恰好一次随事件移动，分别验证主状态转移、Cue/Fill 和 stem PCM。若公共 profile 拒绝，应保留具体边界及最小复现，先修 runtime contract，再扩大 editor。早/同帧取消与晚清房独立验证；晚清房按实际 receipt 选择退出边界。听感 A/B 独立于 PCM oracle。
5. 当前树经 release gate 独立审查后才能给完整 v1 release 结论。Windows 路径媒体修复、Job Object custody、private DACL/同卷无覆盖 Save As、native browser；之后 Live、device/8h 等逐项执行。Windows 验收使用用户指定设备与模型，不在该机开发。

## 5. 维护规则

所有状态更新通过 current-capabilities.json 和依据明确的 receipt。若源变更，重新判断证据适用的精确依赖，不继承旧 PASS。不得用统计/名称/生成文件掩盖未运行、失败或拒绝。保留源、历史、原始证据；无生产发布或 main 修改。

## 6. 2026-12-23 恢复与清洁环境结果

- 公开分支实际 clone 的 HEAD/tree 与第 1 节一致。Zig 0.16.0 重新准备；Node 24.24.0。
- 此前的 7453fb2 完整恢复 bundle 三部分已从历史备份重新获取；独立 bare Git 仓库验证 bundle、head 7453fb2139883a387d17892ffc25f1c258b85cf0。源恢复 history 不进入当前 delivery branch。
- 原发布树缺 003/010 synthetic fixture（含 legacy bank rejection binary、current golden hex、原媒体报告、PCM/Opus）。恢复脚本从该精确 Git 对象逐个对照 CURRENT_INVENTORY.toml/manifest.json/LICENSES.toml 的长度和 SHA-256，不产生新 oracle。干净独立 fixture 目录：恢复 21，verify-only 共 27 项通过（另 6 项原已存在）；故意改写单一 Opus 文件后拒绝且保留其字节。原始素材、恢复历史和二进制产物不提交。
- Linux 新 Web frontend build 成功；完整 npm test 在本次运行终态前不得记 PASS。原始 2106/2106 仍仅历史证据。
- 原始 clean native `zig build sme-bank-check` 在构建注册阶段报 FileNotFound/ABRT，还未运行一个 Bank test。原因定位为 TASK-027 的 Unicode helper 注册预检查要求未初始化的 pinned Unicode 数据，即使仅选择 Bank check 也会失败。其数据依赖保留；不能将未执行的 Unicode 检查计为 PASS。准确的后续结果按 receipt 记录。

### Web clean baseline

- Exact original public source 4eb8489 (ledger changes only): build PASS; npm test 2104/2106, 2 fail, zero cancel/skip/todo. Failure A: draft-audition-http.unit.test.mjs, "SYNTHETIC completed draft fetch rejects changed render/output.wav", mock terminal timeout before tampering. Failure B: runtime-timeline-ui.unit.test.mjs, "explicit verified WAV load, paused/clamped approximate seek, graph selection and bound WAV download", seek disabled after simulated metadata. Isolated unchanged reproduction selector: both passed 2/2; this does not replace full-run failures.
- B harness emitted loadedmetadata after a fixed number of event-loop turns rather than after real digest verification & URL attachment. Test-only fix: wait explicitly for verified source, then emit metadata. New controlled delayed WebCrypto test holds actual digest until after old premature event-loop window and verifies no early source/seek/autoplay; underlying digest still real. Targeted tests 2/2 and entire runtime-timeline-ui.unit.test.mjs 13/13. No production application source change. Full updated Web suite still NOT_RUN; failure A remains a load-sensitive unresolved terminal-timeout observation; do not just extend timeout or infer production bug.
- Unicode submodule restored to its pinned ecd26be2e82be37609090942c14e518e57e905d8, actual Unicode check 2/2 build steps PASS. An experimental registration deferral was tried locally and discarded, no build registration change delivered. On native retry, Zig child compiler could not use read-only default cache; explicit ZIG_GLOBAL_CACHE_DIR and ZIG_LOCAL_CACHE_DIR in workspace are required in addition to build options for nested compilation. Relevant log outcomes are kept separately.

### Bank gate（当前有效实跑）

在完整恢复 21 个固定输入、恢复 pinned Unicode、显式设置 workspace Zig 缓存、撤销实验性 build graph 改动后，原生 Debug `zig build sme-bank-check -j2 --summary all` 退出 0，10/10 build steps，53/53 tests（music_bank_test 28/28、bank_source_test 25/25）。源代码与第一个 ledger 提交 fb79eae（公开树 b4db5d384a4c6f6e11fcf5509c20f00b5079d425）一致；后来 Web 测试修复与 native 编译输入无关。保留原失败过程与恢复证据；这关闭一次 Linux Debug 命名入口的执行缺口，而不是宣布 TASK-003 独立 whole-bank robustness、跨平台或 v1 完成。

可复跑命令（源码 clone 根）：

```sh
git submodule update --init --depth 1 third_party/freetype third_party/miniaudio third_party/ogg third_party/opus third_party/unicodetools
# use the exact verified backup Git repository, not copied/rebuilt goldens:
python3 scripts/restore_sme_test_fixtures.py --history-git-dir /path/to/local/recovery.git
python3 scripts/restore_sme_test_fixtures.py --verify-only
mkdir -p .zig-cache .zig-global-cache
export ZIG_LOCAL_CACHE_DIR="$PWD/.zig-cache" ZIG_GLOBAL_CACHE_DIR="$PWD/.zig-global-cache"
zig build sme-bank-check -j2 --summary all --cache-dir "$ZIG_LOCAL_CACHE_DIR" --global-cache-dir "$ZIG_GLOBAL_CACHE_DIR"
```

Source-only delivery still needs access to the exact synthetic test inputs; the restore tool does not silently download or regenerate them. Full clone/release CI must define distributable fixture provision separately. Native GPU, fonts and remaining device/frontend platform gates are not run by this named check.

### Task 006 public runtime owner baseline

Linux Debug five named entries: 35/40, 18/20 build steps, exit 1. Voice 18/18, Occupancy 2/2, Budget trace 3/3, Optional low-level 9/9, Optional owner 3/8 (5 crashed). Crashes share exact source location src/music/resident_runtime.zig scheduleTransition planner_query diagnostic. Ordinary resident path may legitimately have no streaming preparation; diagnostic arguments evaluated eagerly even if live diagnostic disabled. The existing prepare_enter diagnostic already guards null preparation. This is a genuine correctness defect, not a performance issue. Fix scoped to planner_query argument (no planner logic, acceptance, schedule, replay rules or test expectation changes). Re-run the actual owner suite, then the whole affected suite on the updated tree; do not count pre-fix results toward updated release qualification.

修复 commit 5e17216f3b18c7b662b22bab391a4150de1a8eb6（公开等内容 f22a207b573ceb5bcd02bf09f5c71326678d339d），tree b3fae68a5c34aaaae0ea9c02b268d730066066fe，resident_runtime.zig blob de7e2877dd3c45b8934a1621b368930babd19f64。先复跑 optional owner 8/8、exit 0；再同源完整五入口重跑：40/40、20/20 build steps、exit 0，原四套 18/2/3/9 与 owner 8 全通过。原失败保留。没有改变调度器或测试值，也没有将旧分支未验证的 Windows 修复引入。TASK-006 整体独立审查、ReleaseSafe/Windows 及其他 profile 仍开。

最后在同一修复源 tree b3fae68a5c34aaaae0ea9c02b268d730066066fe 复跑 Bank + Unicode：53/53、12/12 build steps、exit 0；Unicode 官方 fixture check 成功，未修改构建图。故该源 Linux Debug 两组 53 + 40 均已实跑通过。仍不合并为 release 百分比，不替代独立审查。后续优先真实 room-clear 公共 runtime loop 与 Web 当前版本回归/HTTP 终态超时定位，保留原生 Windows 等平台门槛。

## 2026-12-23 Phase 2：实际音乐源包 + 游戏清房因果回归

- Web 续作 f7182b3（tree 4c6e19e3a8d6571bf3b9fbc7c3612fb2669e1455）：干净检出 Linux Node 24.24.0，build PASS，npm test 2107/2107，0 fail/skip/cancel。历史失败堆栈定位在成功 draft audition 的 terminal 等待，而非 session open 或 WAV mutation 拒绝；本轮未复现，不冒充已找到根因。
- 恢复原始 Lantern source package 的 10 个缺失源码/清单/授权文件（来自精确 7453fb2 的源码，按原清单验证，未推送恢复 Git 历史或 WAV）。旧 stage manifest 中两个 compiler 源文件的 pin 来自旧 4ebcb5d；复核后绑定本候选的实际文件 SHA256，连带刷新 5 个依赖 stage manifest 的 source-package pin。不改音乐、验证器、路径 guard 或 production source。7 套 source contract 均过，98 个独立 source tests 通过（stream-direct 先 18/24 + 6 skip，提供真实生成素材后 24/24）。此源码树 cf26b8726a4ba3c4d9e32104baeb289ff634a45c（公开 5b2763f2a9777c786421c0fca9f26b8c8154aa94）。
- 原有真实 Lantern 16 条 MIT WAV 均与原 SHA256 一致；经过实际 Compiler 生成 Bank SHA256 389e73d089d770cb4fb67f470616f26bb1afd01c40adb96826011d02c06cc19f，1,283,744 bytes。原四状态 demo 及独立程序 Oracle 均 PASS：两轮循环、8 次完整 6000-frame transition；1,635,584 stereo PCM sample 比较、0 mismatch、max abs err 0.00003051967260215421（tol 0.00006），48,000 overlap frames 完整比较，3,200 startup/stop frames 按旧 contract 排除。WAV SHA256 abd30c40b01fe1687cf80bce8b4214b48e8d2c8179e39f9680e5218cfc333297。此固定循环无有效 Fill/Stinger。
- 另用已存在的 native owned scene fixture/decoder，而非另造 Runtime：一次编译同一合成源 Bank，分别 fresh owner 执行 no-clear / early clear / late clear / late clear sidechain bypass。实际 public requestSceneState 进入 combat（96640），仅收到 clear 的 host 才触发 next-beat overlay、接受后提交返回 explore；重复事件不另发请求。注意这不是 production 原子提交，也没有 shipping_game 或 Web editor 的实际 game host。清房事件帧分别为 114688、162816；实际 Stinger 起音 120640、168640（相差 48000 帧），终止 168640、216640；两组实际回切 Cue 帧均为 192640。No-clear 在验证终点仍为 combat，0 overlay / 0 compression；late 覆盖整个 6000-frame 交叠，bypass 保留同样 Stinger 而独立 PCM 证明 0 compression。总计 1,911,808 PCM sample（每组 477,952）无超差，最大约 3.12e-6，容差 0.00006，保留起始 1024 帧及 Stop 边界排除；sme-runtime-constant-tempo-stinger-sidechain-v1-check 8/8 + sme-runtime-owned-scene-cycle-check 15/15，11/11 build steps，退出 0；实际测试源码树 2faa4ac02fdccaba3db03a81e77694f7b879fe2e（公开 061489e77414b6a1938f6acdf87e1e21891d9f50）。
- 新 sme-runtime-room-clear-fill-admission-check 1/1（8/8 build steps，退出 0），公开 4127b012cfe4bc3bd244480c92c82e76b4528f9f，tree 9075ad6d5971956a21d362821d3103a9091853a8。将同形态 Bank 未使用的零步 sentinel 改成一个真实有限且可达的 continuous bridge，明确正长度、Cue、相同 6000-frame overlap，transition_validator + Bank.build + MusicBank.load 均成功。组合 profile 的真实 load 返回 unsupported_capability，provider bind/open attempts 0，所有 owner 分配释放。这是能力 admission 的负例通过，**不是 Fill 播放通过**。首个已知边界为 validateOwnedSceneGraphV3Content 的非零 fill_steps table 禁入及后续 rule/path.fill 守卫。当前 sidechain constructor 仍仅支持 offline；现有 Runtime 不是 shipping_game 可交付完整 SME。

下一关键工作：基于这个真实负例扩展 **一个** 合法的 nonzero Fill + Cue/stream/layer/overlay/Sidechain profile，首先明确 planner 的阶段窗口、provider lease、render receipt、取消/失败/回滚。实现后同一 Bank 走 absent/A/B、独立 Stem/Fill/overlay/duck PCM 检验；加入跨 Cue 的 late clear 和 pre-entry cancellation，再对接实际作者项目和统一公共 game host。保留旧 profile 拒绝越界测试，不能改 capability flag 或删 guard。当前例子是四层同时混音和场景间切换，不等于任意动态 layer reconfiguration。完整 SME v1 仍 NOT_QUALIFIED。

## 2026-12-23 Phase 3：混合滚动 Fill 首个有效切片

已发布源码 commit 40a3915908ad8749e320b4ddf822bd1d4d564bec（tree 19ffd7d2e3cf8929f63772e75d7efcc56e1035af）。公开续作分支，main 不变。详见 [technical-debt.md](technical-debt.md)。

- 新显式 offline 120 BPM profile `createSceneRollingFillStingerSidechainV1`：direct edges 保持 6000-frame linear fade；恰一个 hard-cut edge 使用一小节 (96000 frames) rolling Fill，并保留真实 Stinger + fixed sidechain。采用独立 stable transition id，Fill 不伪装为 direct curve；普通 direct plan 继续用原 full-span semantics。约束 13 real voices、4 groups、1 stinger；实际 Service ring 8192 不变。使用每 occurrence 独立 PCM/decoder/租约，直接复用 Planner 和已存在的 atomic phase block；源状态在 bridge entry 不提交为 target，只有实际 target receipt 提交。
- 源 fixture 由普通 TOML authoring→compiler 生成有效 Fill（不是修补 Bank 后绕过编译）。两组相同 Bank 的 sidechain enabled/bypass：真实 direct onset=96640，bridge onset=192640，target executed=288640，accent onset=168640，24000 frames overlay 与 bridge 交叠。两组独立解码 PCM oracle 共 1,211,904 samples，0 over-tolerance（max error 0.0000030519162483415296，tol 0.00006），每组 peak 12 windows，stop/unload/Worker close 后 retained=0。该桥重播 source segment 的一小节，不等同独立作曲 Fill 或连续 crossfade Fill。
- Zig 0.16.0 Linux Debug 实跑 `zig build sme-runtime-constant-tempo-stinger-sidechain-v1-check sme-runtime-room-clear-fill-admission-check -j2 --summary all`（显式 workspace local/global cache）11/11 steps、10/10 tests exit 0。原 8 sidechain tests 不变；旧 continuous Fill Bank 仍在原 profile unsupported_capability，provider bind/open 0。早期 compile error/并发源码编辑使首次构建失败，修复后完整实跑通过。未从此声称通用 Fill、任意 BPM/meter、Live、shipping_game、真实 Windows 设备及 release。
- 后续：实际 acquired phase receipt 的公开观测与 stop-before/during-fill 的取消 suffix、回滚及实际故障处理，之后实现具备独立 bridge 素材和逐 hop overlap/可见 PCM/所有权证明的 continuous profile；不得把本次 bounded hard cut 当连续 Fill 完成。游戏事件原子提交与 Web→game host 仍未闭。

### 实际 phase receipts 与 Stop 取消

源码 71692180102f8487f45c935ffe6fe717ffb470ab，tree 7b545182a001b9d4201fd4bdec8f108ca3da38a8。新增 mixed-only `pollMixedFillPhaseReceipt`，返回已有 Render acquired phase terminal（不制造事件，不修改调度）；同一 plan 的实际 bridge / target 两个 executed phase 与 PCM 对照一致。保留独立 request terminal。

- 实跑四组入口首次 38/39：取消测试在只看 snapshot.pending（含 in-flight 尚未发布的请求）时过早 Stop，实际无已发布 phase 可取消；旧断言要求两个取消 phase 不成立。修正测试等待真正 pending_plans owner 后重跑该入口，不改变期望数字、不动生产 scheduler。新核验：Stop before bridge：executed 0/cancelled 2；Stop after actual bridge +16000 frames：executed 1/cancelled 1。两组 committed state 保持 combat，原 target 帧 288640 之后实际 PCM 全零，prepared windows 0，retained=0。该入口 exit0 2/2，8/8 build steps。
- 最终源码仅变更了上述取消测试的等待条件，另外三套编译输入不变：sidechain 9/9（含两组 PCM 及真实 acquired phase 对照），crossfade contract 13/13，owned scene cycle 15/15。合计四个入口 39 个独立 native tests 通过（分两次运行，不冒充首次全绿）。原失败与最终日志单独保存。
- 当前仅覆盖 explicit one-bar hard-cut bridge 路径的 Stop before/during 与成功两阶段；未执行精确同帧争用、overlay 在取消中的联动、fault/recovery、continuous per-hop overlap、独立素材、Live/设备/Windows。完整 SME v1 NOT_QUALIFIED。下一迭代优先独立音乐桥及逐 hop 正确性、清房事件原子化，随后按技术债清单推进。

## 独立 authored bridge（2026-12-23）

源 commit 60416af5be47a586df2f0a7f37d0f0430f6f1e8c / tree c5cbc7100f8ceb67f595bddb192d2a8e719c8d12。保留原 source-replay，以及 mixed 显式 one-bar 硬切切片的 8 个总 segment、16 sources、最多 4 stems/segment、120 BPM/4/4、13 real voices/4 groups/1 stinger、8192-frame ring 限制。额外 bridge 必须是唯一非 state-owned segment，完整独立 Cue/layer/sound 归属，恰由显式 Fill 引用；不能把任意未选 segment 混入。state selector 与直接 fade 验证不放宽。

真实 TOML→Compiler→Bank→public session→Worker/Render→独立 Opus PCM oracle；测试 bank 为 exploration/combat 两 states，另一个独立四 stem bridge，无对应 state/selector。Sidechain enabled/bypass 相同 bank 分别实际执行 combat=96640、bridge=192640、target=288640、accent=168640；每次 605952 stereo samples、24000 overlay/bridge frames，合计 1211904 samples zero over tolerance 0.00006，最大误差 0.0000030519162483415296。每次有 95821/96000 bridge frames 的独立 PCM 与错误的源段重播区分超过 tolerance。实收两阶段执行收据，peak windows=12，retained bytes=0。独立 bridge before/during Stop 复跑：0+2 / 1+1 执行/取消，旧 target 288640 后 PCM 为零，状态仍 combat，windows=0。旧线性 facade 对硬切规则的 InvalidBinding 对应 public source_io；明确 mixed profile 对额外未选孤立 segment 返回 unsupported_capability；两者 provider binds/opens 皆 0。

Zig 0.16.0 / Linux Debug / pinned deps，命令：
```sh
zig build sme-runtime-room-clear-fill-admission-check sme-runtime-constant-tempo-stinger-sidechain-v1-check sme-runtime-owned-scene-graph-v3-check sme-runtime-crossfade-contract-check -j2 --summary all
zig build sme-runtime-room-clear-fill-admission-check -j2 --summary all
```
第一次 54/55：新负例误预期旧 facade 的错误分类，未改生产代码或放宽拒绝条件；按既有 InvalidBinding→source_io 映射修复该测试，第二次 4/4 exit 0；其余三个原实现/测试输入未改变，分别 10/10、28/28、13/13。合计 55 distinct tests across two runs，非一次全绿。原始失败与成功日志均保留。没有 Windows、Live、真实设备或通用 authoring qualification。下一步 continuous Fill 两跳 readiness 与实际执行/cancel/fault，检查 overlap gap、touching、1-frame overlap 的 PCM 和真实 ownership；不能把当前 hard-cut 标为连续。

## 独立 Fill 迟收据/供给故障与 active Stinger Stop（2026-12-23）

测试源码 commit e38ad6934b007818271a2eb88efbb8a481f4af09 / tree 689b39822c34064b81c3b7df1de529ca4dcb817b。**生产实现未改动**，新增真实公开 facade 端到端验收，确认已有机制在独立桥段 + Stinger + Sidechain 的完整组合中工作。没有人造 phase/terminal、直接写 runtime state 或伪造 ready。

同一个真实 authored Bank，bridge 192640，原 target 288640。三种供给故障：

| 故障切点 | 实际 Render underrun boundary | 前缀/后缀 |
| --- | ---: | --- |
| bridge 已实际进入后停 Worker/Control | 207872 | 1 executed + 1 cancelled |
| bridge 第 4 stem 的实际 provider read 返回 SourceReadFailed（1 次）后停止供给 | 208640 | 1 executed + 1 cancelled |
| bridge 进入之前停 Worker/Control，实际进入/故障/后续 gate 同在迟收集区间内 | 199808 | 1 executed + 1 cancelled |

三个 case 均在迟收集之前检查实际 PCM：旧 target 时间后无样本；随后实际 receipt 拒绝、committed state 仍 combat、fault.segment 为独立 bridge、fault_count=1、window_count=0，关闭后 requested allocation retained=0。两个 withheld case 的已经执行的 resident accent 继续至自然终点，故障后只剩该 accent 的 PCM，与独立单声道→立体声系数相符，随后至旧 target 静音。

另一个 active-overlay Stop case：bridge=192640、music Stop=197248，overlay 实际 stopped terminal=197280（预定自然终点 216640）；查询到 Stop ticket terminal 时 overlay 已物理退役，确认真实 suffix cancellation、状态仍 combat、stream faults=0、windows=0；从 197632 至旧 target 后 1024 frames 实际 PCM 0。该 case 不声称精确同一 frame race 或后续 restart/fallback qualification。

Linux Zig 0.16.0 Debug：第一轮 `zig build sme-runtime-constant-tempo-stinger-sidechain-v1-check sme-runtime-room-clear-fill-admission-check -j2 --summary all` 15/15 exit0；新增 active-overlay Stop 测试后同一 sidechain 入口 12/12 exit0，admission 编译输入未变 4/4，最终 16 个 distinct tests。保留两轮日志。连续 Fill/overlap、通用 event transaction、动态 Layer、Windows、Live/device/release 仍 NOT_QUALIFIED。下一实际切片优先短 full-span continuous bridge（未来 Fill tail 必须由完整 request-owned entry window 证明），严格分离两个 hop 的 gain/stop 与 acquired receipt，超出已支持最大并发/窗口或 triple overlap 明确拒绝。

## 独立短桥连续 Fill 两跳淡化（2026-12-23）

生产源码 commit a23f550cca17e9de3a619b8e3dc0382467ddfdc1 / tree 26dd94ce6e644191e51e1bd19bb3c4008527f63f。新增显式 `createSceneContinuousFillStingerSidechainV1`，保留旧 direct/hard-cut profile 拒绝行为。120 BPM/4/4、最多 8 segments/16 source assets、最多 4 stems/segment、一个非 state-owned Fill、两次非重叠 linear ramp 为 2000 与 1500 frames，其余 direct 6000-frame fade；当前 bridge 的完整 entry+tail 必须在真实 prepared window 上限 7168 frames 内。无增大 ring，无 generic continuous/rolling/Live 或 full_runtime flag 变更。独立 bridge 可用多个合法长度，不把 2000/1500 相同假设隐藏在投影里。

- Planner 原始六 phase/token 全部核对，真实两个入场 token（2、5）进入 atomic release/start schedule。Source 当前真实 live group 的 tail readiness 与 future Fill 的 request-owned **完整 entry+tail** 分别证明，另验证 target head >= 第二次 ramp；不是借用 source-readiness 或宣称尚未生成的 PCM 可见。实际状态只在 acquired target receipt 提交。
- 真实 tempo compiler + Planner（resident 元数据，非 Render）合法 1000 BPM 1 frame/tick 的 2001/2000/1999-frame bridge，对应 1 frame gap、touch、1 frame triple overlap。前两者 projection 通过，最后一个合法 Planner 结果明确拒绝，保持 original issued plan digest；逐 phase/token 篡改负例。另实际 120 BPM TOML→Compiler→Bank 的 1975-frame bridge（25-frame 重叠）在旧 source open/bind 前被连续 profile 拒绝。
- 真实 120 BPM authored 3000/2000-frame bridge，gap 1000/touch，enabled/bypass 两种各两次，实际 combat 96640、bridge 192640、target 195640/194640。每次独立 Opus PCM oracle 432384 stereo samples，累计 1729536 samples 零超差（tol 0.00006、最大 0.0000030519162483415296），peak windows 12、retained 0；每次两条真实执行收据。实际源音乐、独立 Fill、目标音乐三个独立四-stem PCM；两 ramp 与真实 Stinger/Sidechain 贯穿。
- Stop 在第一次 ramp 内：bridge 192640，target 195640，Stop 193408，overlay stopped 193440，193792 后静音；1 executed+1 cancelled，committed combat。Stop 在第二次 ramp 内：Stop 196224，overlay stopped 196512，196864 后静音；2 executed+0 cancelled，committed target。两个 Stop 都在 overlay 真正 physical drain 后确认，真实 windows 0、fault_count 0、retained 0。
- Linux Debug Zig 0.16.0 两轮：第一轮 sidechain + admission + crossfade contract + projection 46/46 exit0；新增 Stop 与 marker 负例后 sidechain + contract + V3 57/57 exit0；最终 distinct 76（15 sidechain、14 contract、28 V3、4 admission、15 projection），admission/projection 编译输入未变。另最初 projection 15/15 exit0。保留实际三轮日志。不是单次 76/76。

后续优先游戏事件原子性、vertical Layer 与通用作者→宿主，以避免在固定示例里无限扩展；并保留长 rolling 多跳 continuous、triple overlap、精确同帧竞争、连续 Fill 的真实 fault/restart/fallback、Windows、Live/device/CI 等未关闭 gate。完整 release **NOT_QUALIFIED**。

## 游戏事件原子接纳与 occurrence 去重（2026-12-23）

生产源码 commit 101f95babc6bf08b9041f3be9d17e6e32f1e88bf / tree 6944368dd8ad044f69bda1ba2f0c8a4056980771。公开 owned scene facade 新增 `requestSceneEvent(bank, occurrence, target, overlay_id, sync)`：在同一个 Control owner/guard 内校验两个 sibling、预留真实 generation policy lease（失败 rollback）、scene 入队后仅写入无失败的 source/overlay ownership record。复用旧 scene 入队与 overlay ticket 生成路径。独立 scene/overlay API 保留；不依赖调用者先 trigger、tick 再 request，也不修改 Render 时钟、线程或环形缓存。

- occurrence 为单 session 非零递增 ID（不是 room ID）；仅保留最近一次已接纳的 value tickets 和 intent，旧 occurrence 拒绝。相同 occurrence + bank/binding/transport/device identity + target/event/sync 重试返回原 ticket，无新计划或重定时；冲突则拒绝。ack 后仍返回 identity，不复活已释放的 receipt/lifetime storage。新游戏遭遇应递增 occurrence。
- 真实 fixed 120 BPM 双场景、相同 compiled Bank，五种独立运行：absent/early/late/late retry/bypass。错误 target、错误 overlay ID 被拒绝且 queued_requests=0、overlay 未占用；已有独立 overlay 时也拒绝新 pair，原 overlay 仍正常执行。五组共 2389760 立体声 PCM samples 零超差（tol 0.00006，最大误差 0.000003119452851585436）。
- late 原 event 162816、Stinger 168640、return 192640、overlay terminal 216640；重试在真实 Stinger boundary 后 256-frame step，测试未读取 ticket outcome 前发出（fixture 正常收集 receipts，并非人为停止 Control）。与单次 delivery 的 tickets、实际 overlay start phase、481280 个 PCM samples 的字节 SHA-256 一致；冲突 target/event/sync 和新 occurrence busy 均拒绝。ack 后重试不复活 overlay。第二次遭遇同房间新 occurrence：scene request=5、overlay serial=2，Stinger=312640，return=384640，实际执行；旧 occurrence 1 被拒绝。
- 原 rolling source replay / 独立 bridge / 三种真实迟收据与读失败 / active overlay Stop / 短连续 Fill gap/touch / 两次淡化 Stop fixtures 现改用联合入口，原 PCM、phase、故障与零 retained 生命周期均通过。实际已经可闻的前缀不能回滚。
- Linux Debug Zig 0.16.0：`zig build sme-runtime-constant-tempo-stinger-sidechain-v1-check sme-runtime-owned-scene-graph-v3-check sme-runtime-crossfade-contract-check -j2 --summary all` 独立 57/57 exit 0（15/28/14，pre-format tree d9ce8ded7b737e0a4067f081fe776d9d7e4760a1）；仅 test 的 slice 空格经 Zig fmt 规范化（production 及另外两 suite 输入不变），最终树 `zig build sme-runtime-constant-tempo-stinger-sidechain-v1-check -j2 --summary all` 15/15 exit 0，fmt 和 git diff --check 通过。保留两次原始日志，distinct 57。

**边界**：本轮仅同步接纳全有/全无和重复投递；不是异步两计划共同执行承诺。后续媒体/准备/调度失败仍由两个真实 ticket 各自报告；不能对已听到的声音伪造回滚。实际 ingress credits 耗尽的 lease rollback 及两计划未来发布/取消协调仍需独立故障验证；精确同帧 contention、跨进程事件幂等、通用 shipping game、动态 Layer、作者入口、Windows/Live/device 未资格化。完整 SME v1 **NOT_QUALIFIED**。

## 联合事件实际目标准备失败：未播放取消与已播放保留（2026-12-24）

生产源码 commit c719f458eab526d81f6546d178e9fbe2c18ce760 / tree 211783a599681b14f0641b54086a4045999f6623。联合事件的 resident accent slot 记录 exact scene ticket；真实 scene terminal rejection/cancel 记录 `paired_scene_failure`，并仅在没有 acquired start receipt 时向真实 Scheduler 请求取消（同次 prepare error 出口尝试，失败后可重试）。这是 cancel-if-unstarted，不是 host Stop；若 Render 已先执行 start，不虚构取消，也不停止自然尾音。物理 group/plan/lease 仍由原 collect/receipt 路径退役。独立 overlay API 语义不变，不改变 Render/时钟、预定音乐边界或缓存。

真实同一 120 BPM authored Bank、相同 event=162816，原正常 accent=168640、return=192640、natural end=216640；实际 Worker 的 return 第四 stem provider read 返回一次 SourceReadFailed，而非注入假 terminal：

| 实际故障可见 frontier | Scene | Accent | 独立 PCM 对照 |
| --- | --- | --- | --- |
| 163072，accent boundary 之前 | source_io；旧 return 不执行，combat 保留 | scheduler cancelled，0 executed + 1 cancelled；没有 start/terminal 样本 | 230432 stereo samples，最大误差 7.207e-9 |
| 168960，accent 已开始 320 frames、return 之前 | source_io；旧 return 不执行，combat 保留 | 原 168640 执行收据及自然终点 216640 保留，无虚构取消/提前停止 | 230432 stereo samples，最大误差 2.763e-8 |

晚 case 只延迟真实 Worker（仍真实 Control/Render 推进，实际 source 已供给窗口足以覆盖），在观察到 accent start 之后再指定失败 target read。两 case 合计 460864 samples 零超差（tol 0.00006），独立 battle PCM + 实际 accent/ducking 首尾比对到旧 return 及 accent natural end 之后；没有 stale target 样本、active source underrun，均回到 4 个原 source windows，最终 Stop/unload/Worker join 字节 retained=0。正常 clear、跨 beat 重试、独立/连续 Fill、原 late bridge fault 及 Stop 原测试通过。没有声称“所有异步操作全有/全无”，实际已发声的前缀不能回滚。

Linux x86_64 Zig 0.16.0 Debug / exact pinned deps，fmt 与 diff --check 通过：
```sh
zig build sme-runtime-constant-tempo-stinger-sidechain-v1-check -j2 --summary all
zig build sme-runtime-constant-tempo-stinger-v3-check sme-runtime-owned-scene-cycle-check sme-runtime-authored-scene-timing-v1-check sme-runtime-crossfade-contract-check -j2 --summary all
```
第一轮 16/16，第二轮 38/38（6 constant Stinger V3、15 owned scene cycle、3 authored timing、14 crossfade contract），同一最终 source tree 两轮 distinct 54/54，均 exit 0；不是一次 54/54。原始日志私存。

**剩余**：反向 overlay 异步失败→尚未执行 scene 的协调、精确同帧并发竞争、实际 ingress credits 枯竭 rollback、跨进程去重及通用 shipping_game 仍未资格化。为优先完成真实产品路径，下一切片重用已经存在的 owned layer controller + accepted-only parameter/crossfade 原语，完成显式 bounded scene profile 的动态 vertical Layer；Fill + 动态 Layer、任意项目作者工具及 Windows/Live/device/CI 仍需后续验证。SME v1 **NOT_QUALIFIED**。

## 动态 vertical Layer + direct scene + Stinger/Sidechain（2026-12-24）

生产/测试源码 commit d1a3e8febac4a14d40c71bd9718aaffac0724621 / tree 83424d241ffef2346f8e7c3d11bf6e0a3afdac7e。新增显式 createSceneLayerStingerSidechainV1 和 setSceneParameter，复用已有 accepted-only Director/M2 per-group LayerController、实际 prepared group、scheduler 安装/冻结/retirement，不重写 Render。当前 120 BPM/4/4、非跨 loop 的 direct linear 6000-frame fade，V3 原 bounded scene topology（2–8 state、16 library sources、总 16 stems 且每段 1–4、最多 8 edge），9 voices/3 groups/1 resident accent；不启用 Fill。一个明确的 [0,1] parameter（initial 1、Director 无 smoothing），每个 layer 明确复制绑定，2-point 线性幅度曲线 [0,1]，帧域 attack/release ≤48000，明确 .accepted_only；真实 compiler 产生 curves + logic 表，未用的 true predicate 按精确编译输出验证。旧 profile 和未知/越界参数拒绝。原 Bank/prepared source/window 身份校验保留，新增 exact controller identity 与归属检查。

- Bank 由真实 TOML＋compiler＋16 个既有 source fixture 编译；两个四-stem state，4 个不同 gain curve。旧 constant sidechain profile 加载同一 Bank 实际拒绝，provider binds/opens=0。
- 实际战斗稳定参数 0.75 在 112768 安装。room-clear event 162816、accent 168640、return 192640，target 已准备、源参数 0.5 实际在 192384 安装，512-frame ramp 在旧 group 停止时只推进 256 frames，随后旧源音量冻结而淡化继续。新 target 按 authored gain 入场；同 Director 参数值并不是新 group 的重复事件。
- 四组同 Bank 实际 enabled/bypass × 无重投/相同参数重投：无重投时新 target 保持 authored gain；已 acquire target receipt 后同值 0.5 实际在 192896 安装新 target program。对比 228 个可区分的已进入但尚未调制 target 帧、24758 个调制后区别于 authored contribution 的帧（无重投为 0）；不在 onset 权重为零时伪证。每组 230432 stereo samples，合计 921728 独立逐 stem decode、scalar envelope 与真实 Sidechain 对照零超差（tol 0.00006，最大 2.8321752484350426e-6）。实际二个 group controller、退役后一个、停止后零；新 target 无重投/已调制两种均能继续下一条 scene edge；stream_fault_count=0，所有 provider/window/lease 实际释放，retained=0。
- 本轮发现并修复真实生命周期债：原 facade 的 finalization gate 一律拒绝 lazy layer manager，即使 controller/程序都已退役，首次实际 Close 返回 DrainPending 并保留 42739540 请求分配字节。现在仅新 profile 的 exact manager publication、全部 slot free、tracks/spans/stop credits 为零且其余原 drain gates 通过才进入既有 quiescent Control.destroy；不删除未完成的 program，不伪造状态，不绕过所有者检查。最终四组 actual close retained=0。
- 诊断过程保存原始 16/17（新 profile 对 compiler true predicate 的输出假设错误），修正实际 compiler 产生 push_bool+return_bool、stack_limit=1；临时 filter/诊断编译一次错误和 Worker trace timeout，均未发布；随后 focused 首次播放通过但 close 失败；修复上述真实 manager gate 后 focused 1/1；恢复原 build 入口并在 **最终完整 source tree** 一次通过：
```sh
zig build sme-runtime-constant-tempo-stinger-sidechain-v1-check sme-runtime-stream-crossfade-gain-check sme-runtime-owned-scene-graph-v3-check -j2 --summary all
```
Linux Zig 0.16.0 Debug pinned dependencies，56/56 exit 0（17 + 11 raw gain + 28 V3），fmt / git diff --check 通过。历史 raw accepted-only 原行为、现有 Fill/cancel/overlay/sidechain 均未回归。

**产品边界**：当前 group-local accepted-only，并非 global held-intensity 自动继承。仅发变化的 game host 须在实际 target receipt 后明确重投要保持的值；后续统一 facade/host 应验证无需重投的显式 held carry 策略、多个参数/曲线、Fill+动态 gain、动态编排及实际通用作者导出到独立宿主。本轮仍 offline，非 shipping_game、Windows/Live/device/release 资格；完整 SME v1 **NOT_QUALIFIED**。

## Authored Timing 实际 Runtime ZIP 与独立宿主 A/B（2026-12-24）

生产与测试源码 commit e09d52c1091c5eca3161a397a394399db96df888 / tree db4b5c12b88ccd321ef1f5f13a7e24a6c4d0e674。不是仅复制内部 Build 目录：新增 `authored-runtime-export/v1`、`authored-runtime-handoff/v1`，只开放当前已保存且完成持久 receipt 的 Authored Timing Build。复用 ZIP、下载守卫和 native 完整 inventory、source/policy/script/report/WAV binding；创建、注册及下载验证精确文件与哈希、受限字节/路径、当前 session/artifact/operation，旧可编辑 Portable 和 Live/legacy kit 不扩张。Web 显式能力和新消费者说明，不改变已保存路线。原作者文件不能被导出操作修改；交付原生 TOML、bank、策略、timing、script、provenance、必要 overlay/sidechain，并非无源码元数据的 SDK。

实际 Linux HTTP 同一现有 17-media CC0 源副本：init→Build A→ZIP 下载 A，修改 final region 出口 Cue 9600→10080（+480 tick，loop 268800 frames 不变），旧 A 下载请求 409，Save As→Build B→ZIP 下载 B。独立的同一 native 消费者及相同 script SHA 7952e799f0220f8a6c3b4689331795c006a5ea7eb5f98e9a7bc63f3ef61f9d2f，在 editor server close、原 author 路径迁出后分别从迁移后的 ZIP 目录启动。二者均 702208 rendered frames，独立宿主 WAV 与各自 Build WAV 字节完全一致；实际转移 A/B onset 221440→233440 (+12000 frames)，442240→466240 (+24000 frames)。缺失声明 timing.json 真 native exit 1 (InvalidAuthoredInventory)，不能回退找作者目录。目录隔离/独立进程，非物理跨机或对任意绝对路径的 OS sandbox。

独立既有 timing/PCM Oracle 在两个 host outputs 各比较 1397504 samples，总计 2795008，阈值 0.00006 零 mismatch、max 3.051850947602408e-5；各 12000 fade frames 和 48000 overlay frames，16 个 stem source hash、实际资源收据通过。未到 first loop seam；startup/stop exclusion 遵循 oracle 既有定义。四状态五边 bank 只实际执行两状态/两边；无 shipping_game、Live、设备、任意图或听感资格。

本轮真实构建暴露既有非零 Fill 的 CrossfadeConfig 2→4 字段导致 legacy author CLI 编译失败。保留编译期 ownership guard，明确 scalar optional ?u64 两个 Fill ID 的深拷贝/equal，比对互斥 marker；旧 Preview 入口拒绝该不支持 profile。恢复历史 commit 7453fb2 中六个 CC0 analytic media-pipeline fixture，现有 SHA-256 manifest 逐个精确匹配、非重新生成。Zig 0.16.0 Linux Debug，7 个固定工具 build 通过，`zig build sme-author-preview-config-test sme-author-preview-v1-test sme-scene-author-cli-build -j2 --summary all` 29/29、14/14 steps exit 0。Node 24.24.0 `npm run build`、`node --test --test-concurrency=3 tests/*.test.mjs` 2110/2110、0 fail/skip/cancel；先前失败保留：新增文件未列 kit manifest（修复），两个旧 UI mock 以固定 ticks 等待 digest（改为等真实完成，各 40ms 延迟 digest 测试通过，不改生产超时）。实际首次 HTTP Build 成功但 export 前置角色守卫拒绝，第二次补齐精确 endpoint 后验证上述 A/B。

**后续**：任意受支持的项目创建/import、Fill/Layer 编辑与 shipping game 宿主；Windows native path/media/Job Object、长期设备/Live replay、CI 等仍需闭环。完整 SME v1 **NOT_QUALIFIED**；本轮不是正式 27 epic release qualification。

## 2026-12-24 07:30 UTC：独立 Opus 验收 fixture 恢复；设备稳定性缺口重新证实

已发布的 source 树只恢复缺失的原始合成测试资产，不包含未通过的游戏宿主实验。生产/测试资产 commit 128443f71f6590a3e1fbdb2373f6bad8ae1b4493 / tree 316e59a5e6fcb943b325581ed4d0135b82f28c31。原始历史备份 7453fb2 的 13 个 CC0 analytic Opus fixture（四种声道配置的 source/encoded/decoded 以及独立 bank-silence）按当前 LICENSES.toml 与 12 项 manifest SHA256/size byte-for-byte 恢复；不重新生成 golden，不导入历史提交、私有素材、日志。Zig 0.16.0 Linux x86_64 Debug，精确 pin，`zig build sme-stream-test -j1 --summary all` exit0，8/8 steps，48 executed pass / 49 registered（1 个原有非 token 后端测试在 x86_64 跳过）。实际长 fixture 699051 帧、6 声道、ReadAt 83 次/最大9049 bytes、Render I/O 与 allocation 均0；保留原有回归的独立 race/PCM/watermark 证据，不以此宣称完整 device verification。

真实设备路径实验未发布：复用现有 Miniaudio native null backend 和原始 Bank，游戏状态请求执行 0→2→0→1 并曾完整验证 643584 独立 PCM samples、Stop/Worker join/provider retirement/账目；随后 Debug/ReleaseSafe 的真实复跑出现 stream_underrun。对照未修改的 3380bb6 精确父树，旧 selected-edge 测试也真实 stream_underrun（31488 帧），当前实验对应旧入口在 25344 帧失败；异步 timing/lifecycle 组合不能宣称全通过。已保留实际 failure receipts、原始日志和未发布的实验 patch。初步真实供给证据显示 active layer 可在旧入场 deadline/FIFO 下等待其他层；即便按真实剩余 PCM 紧迫度排序，Worker 完成到 Control 接纳之间仍可能错过消费边界。通知唤醒、固定 ring 内整块补给、deadline 优先以及 concurrent Control/Worker 单独实验未闭合稳定性 gate。未确定所有 underrun 的同一根因；不扩大 ring、不放宽测试、不掩盖失败，也不把新游戏路线或物理设备/Windows 标为已交付。下一步基于实际 job queue/Worker decode/Control accept/Render visibility 的时间线隔离供给延迟；并行的其他产品债（任意项目作者工具、held parameter、Windows/CI 等）仍开放。完整 SME v1 **NOT_QUALIFIED**。

## 2026-12-24 09:30 UTC：clean-clone 资产完整性与自动回归基线

源码/测试/CI commit 0fb3b5153644835cab7ec257ed5b69b9acc6b1ac / tree 822995f3b4617a5ab4318d0249917d98297f753e。旧公开 7801f43 的 `restore_sme_test_fixtures.py --verify-only` 实际失败：8 个 Bank current inventory 原始文件没有被提交；更完整的 native Media 入口又实际编译失败，缺 audio-import 12 个 analytic WAV。两类均从历史精确 Git 对象 7453fb2 恢复，按原 CC0 清单、SHA256/size（有记录时）核实，共 20 个原文件，不重建 golden 或改变生产代码、测试期望。27 个 Bank/Opus、6 个 media-pipeline、12 个 audio-import 合计 45 个原始路径的 hash 校验；独立 core.autocrlf=true 检出验证原先 33 个字节绑定文件，追加音频二进制 -text。故意暂缺原 Bank fixture，verify-only 拒绝后原字节归还。

新增 `scripts/install_sme_zig.py` 固定 Zig 0.16.0 官方 Linux/Windows x64 archive SHA/size、实际 Linux 安装通过；`scripts/run_sme_baseline.py` 校验 commit/tree、未修改 tracked 源、native submodule gitlink、工具版本和原始 fixture，执行命名测试组，fresh receipt dir 保存各步骤完整原始输出、命令及退出码，绝不标 releaseQualified=true。错误 Zig 版本真拒绝、没有运行 native test。运行 native / web 分离（避免本轮资源争抢），例：

```sh
git submodule update --init --depth 1 --jobs 5 third_party/freetype third_party/miniaudio third_party/ogg third_party/opus third_party/unicodetools
python scripts/install_sme_zig.py /fresh/toolchain
python scripts/run_sme_baseline.py --lane native --optimize Debug --zig <verified-zig> --receipt-dir /fresh/native-debug
python scripts/run_sme_baseline.py --lane web --receipt-dir /fresh/web
```

本机实际验证：Linux x86_64，Python 3.12.16，Zig 0.16.0 / Node 24.24.0，固定五个 submodule。初次新入口 Bank 53/53、Voice 40/40、Stream 48/49（一项原有条件跳过）、Author 29/29 且 CLI 真实 build，通过；Media 缺原 analytic fixture 导致编译失败，恢复后独立 fresh-cache media lane 34/34 exit0。恢复后完整命名 native Debug 同一次组合 build，**40/40 steps，204/205 tests（204 pass，1 条件 skip），exit0**。原 Web 全量并行争抢资源时 2107/2110（两个 mock operation 未终态和一个 media-update UI pending 不确定状态失败），记录失败，隔离三个原测试不改代码/期望 3/3 PASS；随后完全隔离新 Web lane、真实 build 和全量 Node test 2110/2110，0 fail/skip/cancel，928995.5ms。精确测试 tree 89e5c5d0eadd2004ae59638c69d760842bc08908；发布 tree 与该树仅有 CI YAML 将 Web 入口限定 Linux 的差异，不改变运行时、测试、runner 或 fixture。

新增 GitHub Actions bounded baseline：固定 Ubuntu 24.04 / Windows 2022 x64 的 native Debug/ReleaseSafe 独立矩阵、Linux Web 独立 job、pin actions SHA 和 Node/Zig，contents read，始终留存 logs/result.json；不自动升级 release 状态。当前 Web runner.ts 明确仅支持 Linux ELF 与 POSIX process groups，因此 **Windows Web 不支持**，不能用 Windows 上执行 Linux 测试 harness 假装资格化。CI workflow 已定义，hosted job 运行/结果需另行核实；Windows / ReleaseSafe / 真实设备 / Live / 8h 均未凭此宣布通过。完整 SME v1 NOT_QUALIFIED。

## 2026-12-24 10:52 UTC：Windows 原生读文件与 fixture 可移植性修复

首次 GitHub Actions [51555882170](https://github.com/in-dreaming/bugu/actions/runs/51555882170)，精确 public HEAD 0207571e32453cb13e6bfb8db7e58a1c7f5082b7/tree f1b07db1d6024a3fb5953db83b52830b129ff76d：Linux Debug/ReleaseSafe 各 204 通过、1 条件 skip，Linux Web 2110/2110；Windows Debug/ReleaseSafe 各 190 通过、13 失败（8 optional-owner fixture + 4 author preview crash + 1 media crash）、2 既有条件 skip。真实失败位置：
- `optional-resident-owner/fixture.zig` replaceOne 找不到精确 LF token `gain_curve="gain-db"\n`。Git checkout CRLF 导致嵌入的 layer-curves/project.toml 字节改变。原对象确有该 token 唯一一次，CRLF 替换后为零；仅添加该 fixture 的 `text eol=lf`，不改变原 source bytes 或测试期望。
- `project.zig` / `media_pipeline.zig` 实际文件读在 Zig 0.16.0 的 Threaded.readFilePositionalWindows .PENDING unreachable。经官方固定 archive 验证的 std 源码，no-follow NtCreateFile 使用 ASYNCHRONOUS/OPEN_REPARSE_POINT 却返回 File.flags.nonblocking=false；原 app Threaded adapter 仅覆盖 app host，普通 CLI/原始 I/O 调用并未覆盖。新增共享 native_file_compat，只当 pinned Windows raw Threaded dirOpenFile 函数身份匹配且 no-follow 时纠正实际 handle metadata；不重开、不改变 resolve_beneath、不放松 reparse/路径 guard、不修改 custom Io/adapted vtable 行为。Project 从实际打开的 handle 额外检查 regular-file kind。POSIX media native open 原样。
- 新两项真实 helper regression：原始 Threaded 16 次 32781 bytes 多 block/EOF/positional read、follow open 保持同步，custom I/O metadata 不被覆盖。直接 Linux 2/2、Windows x64 cross-link（仅编译）通过；本机 Linux 命名受影响入口 73/73、23/23 steps、exit0。Windows 不是以 cross-link 当实跑合格。

修复源码 commit **8ed2a4156ec6362410c72c77c72256d79b7131af** / tree **dde2f85fb982079c7414aad1392b59c48e5ffd69**。先在独立 validation/sme-ci-windows-nofollow-20261224 运行完整相同 CI，未提前移动 continuation；[51566313984](https://github.com/in-dreaming/bugu/actions/runs/51566313984) 实际终态 **5/5 jobs success**，所有 job 上传原始日志/receipt：
- Linux x64 Debug、ReleaseSafe 各 206 pass/207 registered（1 既有条件 skip）。
- Windows Server 2022 x64 Debug、ReleaseSafe 各 205 pass/207 registered（stream token 条件、POSIX FIFO 条件两个既有 skip）；原 13 失败全部成功，新增两项 helper 在两配置各 2/2。Windows 普通 scoped 文件的拒绝 traversal/absolute/symlink 测试真实通过。
- Linux Web 2110/2110，无 fail/skip。

通过本轮明确的 bounded native/workspace CI；不是 VYELI-4080 实机或物理设备、长时稳定性、完整 Windows author/Web（仍只 Linux ELF/POSIX）、Windows drive path/Unicode/进程/DACL 的完整资格。路径、host 和实时运行时其他债仍开放。完整 SME v1 **NOT_QUALIFIED**。

## 2026-12-24：只读 native draft 的 Windows 路径兼容

上一正式分支 e71dcdabb622e44e18d917c62fe14290dcb2df80 的独立复跑 [51569902040](https://github.com/in-dreaming/bugu/actions/runs/51569902040) 同样五 jobs 全过。继续解决旧 `sme-web-draft-preview` 原只接受 '/' 的真实入口缺口，**不扩大写权限或声称完整 Windows Web**。

- 原生 Windows 接受 drive-rooted（如 `E:/目录 空格`、`E:\\目录 空格`），支持两种分隔符及 Unicode，正确拆分盘符根下的 plan parent/leaf；UNC、设备 namespace、drive-relative、rooted-relative、ADS、空/点/保留名及尾部非法字符仍拒绝。POSIX 路径合同保留。
- 外部目录逐组件 no-follow，并在打开后以实际 handle 检查 kind，Windows 可取得 reparse directory handle 时不得继续下钻；共享 Media DirectoryResolver 同样检查中间目录取得的 handle，不以预先 path stat 或重开替代。实际目录 symlink 拒绝、常规 nested 原文件读取成功；非所有 Windows reparse 类型的单独资格。
- 真正的 source-only、故意不可解码测试素材：中文/空格项目和独立 plan，swap 后真实 revision 2 / sound-10-motif、原 project 和 provenance 字节保留；stale revision 无输出、预算归零；symlink project 和 plan leaf 拒绝。此测试在 Zig test 进程内调用同一个 web.execute，不是 PE 子进程。实际 Windows hosted checkout 在 D:，E: 属 lexical path 测试；尚未在真实 E: 设备上执行。Linux Debug 本机命名检查 47/47 (draft13 + media34)，14/14 steps，native executable build 成功；另实际启动 Linux CLI 的五个非法输入，全部 exit2 / stdout 空。Windows PE 实际编译但没有启动；Windows 命令行/UTF-8/无关 CWD 真实进程须下一独立 gate。
- 源码 commit **72f0dd67fbbf5e5927f1a2a420d1980d0626162e** / tree **6a3a60c84ffcf50aa953662dde8d51c52e1d1ce8**，仅先放 validation/sme-ci-web-draft-path-20261224，实际 hosted [51586067997](https://github.com/in-dreaming/bugu/actions/runs/51586067997) 5/5 success 后晋级。Linux Debug / ReleaseSafe 各219 pass/220 registered（1 原条件 skip），Windows 两配置各218 pass/220 registered（2 原条件 skip），新增 draft suite 两平台两配置均13/13。Native 69/69 steps；Linux Web 2110/2110。新增 CI author lane 命名入口 `sme-web-draft-check sme-web-draft-preview-build`，保持原门槛。

此切片仅覆盖只读 draft adapter、共用媒体 resolver 与命名 CI。Graph V3/其他输出路径、Windows 真实 PE 子进程及 Job Object、DACL/owner/reparse 底层 custody、同卷 atomic fresh publication、Windows 浏览器、VYELI-4080 验收、Live/设备/8h 均未完成。完整 SME v1 **NOT_QUALIFIED**。

## 2026-12-24：实际 native draft 子进程独立验收

上一正式分支 fe16b91524a3f151230bbe967f890a6f5e08c9fc 的独立 CI [51590596386](https://github.com/in-dreaming/bugu/actions/runs/51590596386) 5/5 success。此轮仅补上真实执行入口的验收缺口，不修改 production runtime 或 Windows Web launcher。

- 将已有故意不可解码的 synthetic fixture 初始化与相同 swap/save action 抽为共享测试模块；test-only exporter 在 fresh 目录生成相同源/媒体字节、独立 plan 及真实 symlink。Author CI 使用 fresh --prefix 安装本轮编译的 exact native executable，Python shell=false 明确 argv，在无关 Unicode/空格 CWD 启动实际子进程，不复用旧 zig-out 或在 Zig test 进程代理调用。
- 实际 Windows hosted D: 盘符、原生反斜杠和正斜杠两种 argv，Linux POSIX 两次等价运行；合法跨目录中文/空格 project + plan 实际 exit0、3169 字节 stdout 严格 UTF-8 JSON，revision=2、两 layer 正确交换、source/plan digest 及未发布/未 validation 状态。stale、项目/plan 链接、traversal、相对路径、ADS 均实际 exit2、stdout 空。每次后 22 个文件内容 hash 与目录/链接 inventory 不变，无关 CWD 无文件产生。Windows linked project 的真实诊断 UnsafeProjectEntry，Linux NotDir；linked plan 均 SourceReadFailed。
- 独立提取四个 hosted job 的 raw base64 stdout/exit/输入 receipt 与本机 Linux Debug 结果比对：**32 次实际 preview 子进程，8 次成功输出全部严格 3169 字节相同，24 次拒绝 exit2/empty stdout**；另4次 fixture exporter exit0。本机额外8次通过。所有22个输入文件在四个 hosted job 的 hash 完全一致。有效输出 SHA256 `391a377e395a0a2ee1db5a6ef57ca27daa3b473f9943a09bb9e9324ebced2286`。
- 源码/测试 commit **c8464cf68a417bef2b5c76f59703247e1a38e24d** / tree **3f9eb46332fe07185035e09a788be41f914caac2**。本机 Linux Debug author lane 42/42 Zig tests，23/23 steps，加8个真实进程全过。独立 validation/sme-ci-native-draft-process-20261224 实际 [51606945385](https://github.com/in-dreaming/bugu/actions/runs/51606945385) 5/5 success：Linux 两配置219/220、Windows218/220（均原有条件 skip），72/72 build steps 各配置，加独立实际进程8/8；Linux Web2110/2110。新的进程 gate 单独记录，不把它加进 Zig test count。只在独立候选通过后晋级 continuation。

当前已证明该只读 draft CLI 的真实 PE 命令行与输出，**不是 production Windows Web launcher 或进程树托管**。Graph V3/其他 native path、Job Object 下父子退出/超时/断连/无关进程、DACL/owner/reparse 安全和同卷 fresh publication、VYELI-4080 验收、物理设备/Live/8h 仍开放。完整 SME v1 NOT_QUALIFIED。

## 2026-12-24：普通 Graph V3 Windows 只读打开与保存历史回放

上一正式分支 3f85d43053bd05f7e10f9330bbd0a8909404ed02 的 CI [51611503481](https://github.com/in-dreaming/bugu/actions/runs/51611503481) 5/5 success。此次范围为普通 Graph V3 `sme-author-graph-project-v3` 的 read/apply/preview，不把其他角色或写入外推为通过。

- 将已验收 native drive-root 解析、根/文件分割与 acquired directory handle kind 检查提到共用 project 模块，Web Draft 继续原入口。Graph V3 read/apply/preview 用该路径打开项目和独立 plan；Windows init/save/build 明确在任何出版前拒绝 UnsupportedWindowsPublication。Linux 原写路径和 outside()/fresh publication 条件保留。Graph 自己的 Capture.walk 同样检查实际 acquired ordinary directory handle，不只依赖列举 entry.kind；保留空目录和完整 inventory。此安全检查是防御复审，不宣称发现真实漏洞。
- test-only fixture seed 复用既有 Graph source metadata 方案及项目原始 CC0 analytic mono.wav（原 2400 sample frames），重复现有 PCM 至既有测试 loop 384000 frames，未创造新音乐。真实 Linux Graph CLI **init + save** 实际通过编译/出版，retarget edge-1，revision2/generation1，original_modified=false；27 个文件、7 个目录（含 marker empty）、origin/journal/authority/policy 完整，非 Runtime ZIP。紧凑 exact manifest 逐文件 base64/媒体来源与 SHA 核验，恢复所有实际保存字节，非伪造 authority。
- 四个 hosted native jobs 共 **50 次实际 Graph CLI**（Linux 每配置11，Windows每配置14，真实 D: 中文/空格项目/plan、无关 CWD）。16 个正例：8 个 read 输出各2584字节，8 个 undo apply/preview 各2592字节，跨 OS/config 与本机逐字节匹配；read revision2/generation1，Undo projection revision3/saved2/generation1、edge-1 实际恢复，不修改 saved project。34 个负例 exit1/空 stdout，包含 6 个 Windows 写入拒绝、stale、traversal/relative/ADS、外部 link、内部 empty-dir link；无输出 publication/allocator leak，全部27输入文件、目录、独立 plan 与 CWD 不变。
- 第一候选 88ea76ebc37de5a3bb0d8755157309e49394706c / tree 02293f1119c653f45333ee8ccd3f68596a66c297 的 [51627329628](https://github.com/in-dreaming/bugu/actions/runs/51627329628) 实际 5/5，50 个 process 行为均过、27 个展开文件/输出精确一致；但独立严格 manifest digest 比对 **失败**，Windows checkout CRLF 导致 SHA babad9a88c65633e30213b720be373346d8c30b3aefa7f830a6810c1995016bf。精确 LF→CRLF 转换复现；仅追加窄 -text 及 manifest exact SHA 门槛，本机真实 CRLF 输入失败、fresh core.autocrlf=true clone byte-exact、本机11/11 复验成功，不改 fixture 内容及 production。
- 修复候选 **d3b89a73cf258a99f2144e2705556d1d0a06fe9d** / tree **926f42e10ac50327fb0195fbb4ad1726f1278db8**，独立 [51632246772](https://github.com/in-dreaming/bugu/actions/runs/51632246772) 实际 5/5 后晋级。四个 native job 75/75 build steps，Linux 各219/220、Windows各218/220（原条件 skip），原 Web Draft actual8/8、新 Graph11/11或14/14，单独计算；Linux Web2110/2110。独立 raw receipt 严格复核本次四主机 manifest SHA `5e4a64a6e4e08a7ddc6cb80749caaca319899aa1fa95cb7b17518fd575df5543`、27 files exact hashes、全部16个正例 bytes 与本机相同。完整保存原失败证据。
- 本机独立 Linux Debug 原 Graph V3 全量 `sme-graph-project-v3-check` **40/40、8/8 steps、exit0，28分钟**，实际出版/历史 reopen、全 allocation failure sweep、源/媒体 custody 均回归；tested source tree 02293f...，后续仅 fixture SHA 检查与 .gitattributes 变更。

当前普通 Graph V3 read/apply/preview 的 Windows CLI 已真实执行，未验证其他 authored roles 或完整 Windows Web。Windows private DACL/owner/same-volume publication、Job Object 真实宿主托管、设备/Live/8h、完整 v1 和实际 VYELI-4080 验收仍开放。完整 SME v1 NOT_QUALIFIED。

## 2026-12-24：独立 Windows Job Object 生命周期与句柄所有权

- 新 test-only native Win32 PE probe 与独立 CI `scripts/check_sme_windows_job_custody.py`，以 Zig 0.16 `cc -O0/-O2`（不是 Zig Debug/ReleaseSafe 语义）在真实 Windows Server 2022 x64、中文/空格 executable 路径运行。仅启动当前测试程序，不启用 production Web launcher，不在用户机器执行。Job 非继承且匿名，KILL_ON_JOB_CLOSE；JOB_LIST + CREATE_SUSPENDED，检查实际 job membership 再 resume，不使用 shell 或按 PID 广泛杀树；独立 child-ready/stop/done、实际进程 handle 及孙进程 membership。
- 首次 [51644834938](https://github.com/in-dreaming/bugu/actions/runs/51644834938) 两个 Windows job 均失败：graceful 与 deadline 通过；最后 Job 句柄关闭确实 reaped 已 ready 的 worker，exit code **0**，旧测试误认为强制结束必非零。用独立 cooperative done 事件区分：实际 handle 在 15s 内 signaled（worker fallback 60s），stop/done 均未触发，且此前真实 ready/alive；deadline 仍严格要求 2816。仅凭 exit0 或 stdout/EOF 不得提交产物。
- 第二次 [51645511466](https://github.com/in-dreaming/bugu/actions/runs/51645511466) 两配置 7/8，七种实际生命周期通过，最终冷进程总 handle count 不等，未晋级。第三候选增加直接句柄 acquire/close ledger、每个场景回到只保留无关 sibling 的7个显式 handles、冷轮完整记录与同进程第二轮严格稳态 equality。两配置都在第一 unrelated sibling ready 前出现一次性进程句柄增加12（冷46→58，具体 OS/runtime 来源未确定），每场景65/explicit7，两轮结束58/explicit0，暖轮58→58，未假设冷总数必须为零或隐去失败。明确不是 8h leak qualification。
- exact source **f2356451c2d82904e0aa9eef2734e594f1e5bcff** / tree **4be138872b285468986c4f6e034a77bdcc3d5c7c**，独立 [51646201443](https://github.com/in-dreaming/bugu/actions/runs/51646201443) **7/7 success**。Windows O0/O2 各两轮7种真实场景 +1 balance，合计28次场景/2 balance：正常退出、deadline、最后 handle close、worker-first descendant、owner normal/abrupt exit、unrelated sibling survives。退出 code0 不代表 cooperative completion；完整实际输入 C source SHA `870926eaecc4f2a81a43f40ab75b59aac23fef97066af081d7e9de49c7ad00d1` 两主机一致，stderr empty，独立 raw receipts 严格复核。既有四 native jobs 75/75 steps 各自成功，Linux219/220、Windows218/220（原条件 skip），Web Linux2110/2110。保留两次失败原始证据。
- 此项只证明独立探针中已 admission 的 Job 生命周期，未证明任意 CreateProcess 内核中途终止、真实 Node/control EOF、生产 pin/PE launcher、DACL 或原子发布。后续 production supervisor 必区分 normal+confirmed empty、interrupted+confirmed cleanup、terminal lost/custody_unknown；后两项不能发布产物，即使 worker exit0/有效 stdout，保留 quarantine。完整 SME v1 NOT_QUALIFIED，设备/Live/8h 仍开放。

## 2026-12-24：可复用 Windows native supervisor + Node 终态 transport

- 新 `tools/sme_common/windows_supervisor.c` + `tools/sme_web_editor/windows_supervisor.mjs` 独立可复用 transport。native 对 acquired ordinary PE leaf 做 BCrypt SHA256 pin（持有拒绝写入/删除的 handle 到 launch；不宣称祖先目录 DACL/identity 已验收），精确 Windows wide argv quoting，JOB_LIST + suspended + 实际 membership before resume；仅继承 worker 独立 stdout/stderr writer 和 NUL stdin，不继承 supervisor control/terminal/job handle。Control cancel byte/EOF、deadline、remaining descendants，合计严格 log cap，fresh exclusive worker logs；只有实际进程退出、Job active0、pipes EOF、flush 和独立 terminal receipt 才报告 known。Node 必须收到可信 supervisor exit/terminal+exact log lengths，worker stdout 不能伪造 terminal；normal != business success，interrupted/unknown 不具 publication eligibility。
- 首候选 [51662822706](https://github.com/in-dreaming/bugu/actions/runs/51662822706) 两个 Windows actual gate 各9/11：原生错误 pin、真实 Graph read/stale/retry、argv、cancel/EOF/timeout、logcap 通过。worker-first 已实际退出17、Job active0、interrupted，但测试期望孙进程 stdout 在没有 STARTF_USESTDHANDLES 的 CreateProcess 中继承，实际为空，最后 lost-terminal 未执行。修正 test-only fixture 在孙进程实际 inherited ready event signaled 后由 direct worker 输出 descendant PID witness；不改 supervisor/adapter 或放宽 cleanup 判定，保留两次原失败。
- exact candidate **6a1f7d26074fb45566ce1a1d28d35f87c9ea1c41** / tree **d6582bbb0684ad163380f6778e8c27e6acd81e78**，独立 [51665557417](https://github.com/in-dreaming/bugu/actions/runs/51665557417) **7/7 success**。Windows Debug/ReleaseSafe 各10 actual transport +1 native wrong-pin rejection，共22。3 positive graph read/retry/argv per config：真实 read+retry 2584 bytes SHA c9b29264632848ad1421255486e29e408ad51b3538a28c67a041c4270f16cbff；stale normal exit1/empty stdout/284-byte StaleRevision+published=false diagnostic，非 interruption；下一次 read byte-exact，原27文件/7目录及 plans 和 CWD 不变。Unicode/空/引号/反斜杠 argv 72-byte exact。取消、EOF、deadline exit2816 active0；4096 combined cap 严格；worker-first actual readiness、exit17、active0 interrupted。**实际 kill supervisor**：真实 worker 已输出类似成功的 JSON，独立已打开 process handle watcher 确认 worker exit0，但 Node 丢失 terminal => custody_unknown，仍禁止发布；每配置3 watcher receipts、无关 sibling survives。两配置全部 raw base64 和 terminal counts 独立复核；错误 pin 未创建 log/worker PID。
- 原 native 4 jobs 各75/75 build steps，Linux219/220、Windows218/220（既有条件 skip）；独立 Job Object O0/O2 各14 lifecycle+1 balance regression，Linux Web **2113/2113**（原2110+3 terminal contract tests）。当前 C source SHA818993c37522ef2e6aedc53e543451217affb10b0c2ff784256c3db58231367a，fixture corrected SHA210f5d53f4b22427ba2eb4c8f1a43adee36bc576981bffd32ba316bfbbab553f，Linux 交叉 PE 只算 build，Windows 实跑另计。
- 仅 standalone trusted-path transport，未接入生产 server.ts/runner.ts、workspace admission、workRoot 监控、PE/ancestor DACL/owner/identity、same-volume fresh publication 或 Live。`publishEligible` 仅进程终态资格，业务 artifact inventory 和发布安全仍必要，普通 Graph Windows 写入仍明确拒绝。后续先做 Windows private filesystem gate，再按生产 server 的现有 recoverable native rejection、cancel/unknown/quarantine 合同接入；不因本项打开 Windows Web 或宣称完整 SME v1。

## 2026-12-24：独立 Windows 私有文件系统与实际 payload no-clobber 发布

- 新 `tools/sme_common/windows_private_fs.c/.h`：作用域是 caller-trusted acquired local NTFS parent，单一受限 component。Fresh relative `NtCreateFile` 创建时指定当前 TokenUser owner、protected exact one-user DACL（FILE_ALL_ACCESS 用于 ACL，非每个 handle 的权限请求）；不先创建宽权限再修改。Actual READ_CONTROL `GetSecurityInfo` owner/DACL + acquired `FileAttributeTagInfo/FileStandardInfo/FileIdInfo`，拒绝 reparse、非预期类型、文件多 hardlink；private parent 验证、bootstrap 单独明确可信 acquired parent。无任意祖先路径 custody 或对恶意同用户/admin 安全声明。
- 只允许同卷 expected acquired payload ID 的 native `NtSetInformationFile(FileRenameInformation)` relative held destination，no replace，随后 acquired final reopen 确认同 ID/owner/DACL 才返回 PUBLISHED；非 collision 的不确定操作/后检查失败返回 UNKNOWN，不能重试或按名称清理。调用方仍需验证完整 staged/final tree 数据与权限、写入者 API。显式 movable payload 持 DELETE，destination/ordinary parent 仅 traverse/read attributes/READ_CONTROL/SYNCHRONIZE，仍拒绝 DELETE sharing。私有外容器不等 final payload。
- 第一实际候选 [51679391445](https://github.com/in-dreaming/bugu/actions/runs/51679391445) 两 host 新 probe 各2/13：实际 owner/DACL 与 staging payload/nested/file ID/bytes 已过；Win32 `SetFileInformationByHandle(FileRenameInfo)` held-relative rename error87。第二候选 [51679839736](https://github.com/in-dreaming/bugu/actions/runs/51679839736) 改为 documented native directory-relative rename 后两 host 仍2/13，error32 sharing violation。依 Microsoft FILE_RENAME_INFORMATION 目标目录 access/share 契约，减少 parent **desired access**（不放宽 DACL/DELETE sharing），专用 movable payload DELETE；真实 held-parent DELETE open 负例证明保持 custody，非绕过校验。保留4个原实际失败日志，未晋级。
- 最终 exact source **78714be669549ab84fb9f9093453ef798cb1fe00** / tree **b4a77eb5eb1e6cc0acdf83af888079d1f4b11ac2**，实际 [51680379056](https://github.com/in-dreaming/bugu/actions/runs/51680379056) **7/7 SUCCESS**。Windows Server2022 O0/O2 各14 native private cases（28/28）；源/头/探针 SHA 两 host exact。Outer/payload/nested/sample file 分别获得 volume serial/file ID，实际原子 rename 后 payload/nested/file ID 和 exact private owner/DACL 不变，outer ID 不变且未当 payload。独立观察者实际 absent1→present1，查看完整目录/11 bytes `000102ff7f8041007a9e5a`；两 host 保留已有目录、其文件及已有 file leaf 身份/4 bytes `510052ff`，collision183，第二 staged 树原样保留。wrong expected payload ID、ADS/path/reserved、actual wider DACL、expected owner mismatch、目录/file symlink、dangling symlink 不穿透新建、hardlink count2、wrong kind 全拒绝。Python 独立实际最终 inventory 与 bytes、链接/硬链接检查通过，raw receipts 逐 identity pair 严格复核。
- 原四 native jobs 75/75 build steps 各自通过，Linux219/220、Windows218/220（原条件 skip），Windows actual supervisor 11/11 各配置仍过，Job custody 原14+balance 各过，Linux Web2113/2113。此项是独立可信 NTFS primitive，不是正式 Windows Graph init/save/build 或 Web writes。尚须接入 Zig writer 的 handle-relative create/open 和每个实际子文件 DACL、全树 walk/custody、可信祖先 roots、异常部分产物处理、实际保存/编译/发布；同卷 rename 可见性不是断电持久性或恶意并发全证明。完整 SME v1 NOT_QUALIFIED。

## 2026-12-25 Windows Zig prepared-tree writer（真实 saved Graph 整树）
- 新 `windows_private_writer.zig` 与 narrow C ABI `windows_private_writer_io.c/.h`：逐项相对创建 protected owner/DACL、获取 file ID（文件单 link）、保持 payload 句柄；write+FlushFileBuffers；逐层重新打开、完整精确 children name/kind/count + file bytes/ID pre/post 验证；全部子句柄离开其作用域后执行 held payload 同卷 no-replace rename。终态明确 rejected/published/unknown，从实际 rename 调用开始保守 UNKNOWN；未使用 mutable name 清理、自动重试或覆盖。只接受 caller 持有的可信 private parent 和已准备内存 tree，不解决任意父路径/source separation 或 hostile same-user/admin。
- 初始源码 938554b78c785fec4e528eb8afb4859629a7bf7d / tree ae2e5eca6714afae81fdb77435be7af21abad97c，CI 51695293232 两个 Windows custody 实际 6+6 通过；四个 native job 因 tests/sme 下 nested Zig probe 违反原有 flat discovery 未执行任何 native tests。测试 probe 移至既有 tools/sme_authoring/tests/，不放松 registration 或修改 writer 行为。保留失败记录。
- 实际候选 **75ada72aedf0ed3ceb7ef046680a00472c5beae4 / 8e57e4047a63174e003e3711d707b4c66f5268fe**，[CI 51695928780](https://github.com/in-dreaming/bugu/actions/runs/51695928780) **7/7 SUCCESS**。Windows Server2022 Debug/ReleaseSafe 各2个独立 jobs（159805461135/155 custody，159805461065/159805460661 native），每个6 terminal outcomes，共24；实际 prior gen1/rev2 Graph 保存 fixture 27 files/7 dirs，包括 empty、authority、journal、原有音频 fixture。独立 Python exact inventory/hash：正常发布；不同 bytes 的第二候选 collision 拒绝且已有 target identity/bytes 保持；reserve 未创建；pre-rename 注入保留 staged 全树、无目标；实际 rename 后仅注入最终验证失败，UNKNOWN，目标实际存在且完整、未自动 retry/overwrite/delete，源始终不变；invalid traversal fail closed。Windows checkout 新文件 CRLF source SHA 在4 host 一致，逐个核对 Git LF 到 CRLF 的精确变换；原 native FS 两文件已 pinned LF。非所有恶意并发或崩溃耐久性证明。
- 实际发布目录被独立 native Graph CLI read/apply undo 两配置各2次，stdout exact：read 2584 bytes SHA c9b29264632848ad1421255486e29e408ad51b3538a28c67a041c4270f16cbff；undo 2592 bytes SHA 01e1a4cdc672701ae3ecf12af43c2be5a0a4e8a38615ba4f6acec71d97095cc8；gen1/rev2 恢复，undo 产生 dirty rev3 并恢复 target edge，源及发布目录未修改。Linux native 各219/220、Windows 各218/220（原 conditional skips）、各75/75 steps，Web Linux 2113/2113，既有 supervisor/custody/private FS gate 均通过。
- 这是实际 Zig prepared-tree publication 与发布 Graph 读/撤销，不是 State.publish 的编译和编辑保存集成。Windows init/save/build 仍拒绝；下一步复用真正 ProjectWriter file manifest、预发布 semantic replay callback 与原项目复核、acquired parent/ancestor separation、typed UNKNOWN CLI 诊断，随后 production Web server/runner。其他 authored roles、shipping runtime、Live/device/8h、完整27项独立 release 均 NOT_QUALIFIED。

## 2026-12-25 Web 试听 test 同步回归
- 上一已验候选 51695928780 本身 7/7；晋级仅 ledger docs 后 [51699648139](https://github.com/in-dreaming/bugu/actions/runs/51699648139) 实际 6/7，Web 2112/2113 唯一 `frontend-constant-tempo-arrangement.unit.test.mjs:174` 的 isAudioCurrent() false。其他六项 native/custody 成功，不能将该 Web repeat 当 all green。原测试文件未改变。
- Exact 原文件 isolated 1/1。受控验证：实际 WebCrypto digest 延迟到原 six-timer helper 完成后，原 true 断言确实 false（0/1，保留 expected red），证明该 barrier 不保证异步 hash 完成；未独立复现 CI 的特定时序，不声称生产故障或直接修改产品超时。测试层改用实际 poll entry 与 isBusy retirement（含 draft audio verification）；default/custom 新 hold/release real digest 验证旧 barrier 后无 URL、不可试听/无 autoplay，release 后实际 SHA 核验及绑定 URL、paused、0 play、切换 route 清除并 revoke；cancel/navigation/changed-plan 在确实退场后无音源。Focused 10/10。
- Local full build PASS、npm test 2108/2114：新旧本项目测试均 PASS，另外6个未修改 draft-audition-http mock terminal 超时失败；隔离完整 HTTP suite 46/46，无代码改动。保留失败与独立 pass，负载关联尚未证明根因，不延长生产或测试超时掩盖。
- Exact 候选 **f8e31d1d49857e2d2f98fba4508edbf4679fc3dd / tree 458125f422bd75b18a2683c28b5d13290602ee8b**，[CI 51703842640](https://github.com/in-dreaming/bugu/actions/runs/51703842640) 7/7 SUCCESS；Web 2114/2114，native Linux219/220、Windows218/220 each、75/75 steps；Windows writer read/undo/standalone custody regression 通过。只变更一份测试，不以此声称生产 Web、未完成 Graph State.publish 或完整 SME v1 已通过。

## 2026-12-25 真实普通 Windows Graph Init/Save
- 显式普通 Graph CLI `--windows-private-output v1`，实际 `provision-private-root` 新建受保护目录（不接管已存在目录），`init/save` 调用真实 State.preparePublication：原有 compiler/media/quality/contract、journal/authority 生成、ProjectWriter 同一5份 metadata 及全部 retained tree、真实 staged 和 final root semantic reopen/replay。保留 POSIX writer 路径；无 opt-in、Build、其他 versioned/authored roles 仍不授予 Windows write。独立 test-only fault root，生产 CLI 拒绝故障参数。
- 原生 held chain 从实际 fixed NTFS volume-GUID root 验证（拒绝隐藏 root ancestor 的路径形态），逐级相对 no-follow 普通目录并拒绝 DELETE sharing，保持到编译/写入/回放结束。用 source ID 比较 destination ancestors，允许同一 private parent 下合法 Save As sibling；实际源目录/文件/plan acquired identity、文件 single-link 检查和原有 exact bytes capture/recheck，逐项 private owner/DACL/identity/full tree inventory 写入保持。发布结果保留 rejected/published/unknown 独立终态；实际 rename 后后续核验故障不得解释成 false、自动重试、删除或注册。Provision collision 保守 unknown，不覆盖已有目录。限定可信 caller/private workspace；不承诺 hostile 同用户/admin 或断电/跨卷耐久性。
- Exact source **3d2d998e6877ff9078265369346d51f0f402a890 / tree 7fec9ed133c2932d1b77c4430439948bd32812fb**，[CI 51710648564](https://github.com/in-dreaming/bugu/actions/runs/51710648564) **9/9 SUCCESS**。新增独立 Windows Graph save Debug159853758128/ReleaseSafe159853758084，实际 PE 20 cases each，40/40。真实 raw→Init→read→retarget Save→read→undo Save→read；首次保存 gen1/rev2 完整27 files/7 dirs、authority/journal 和 retained empty 与已有 Linux 真实 fixture byte-exact；再另存 undo gen2/rev3、边恢复、无 dirty。实际 positive stdout 跨配置一致，init/save/initial-read/saved-read 与本轮实际 Linux 原生 CLI 4次输出一致，save read 2584 bytes SHA c9b29264632848ad1421255486e29e408ad51b3538a28c67a041c4270f16cbff；undo saved read 2595 bytes SHA 0b8b985c2078e62af2c087a8f29a78ca0fef3e453e82ec1df8ff7d23b70c2433。原始源及已保存工程、plan、binary 未改。
- 实际同卷 distinct new candidate collision 拒绝保存且完整候选保留、目标身份/字节不变；reserve 失败未 staging、pre-rename 注入保留实际生成完整 gen2 tree；rename 后故障实际目标可见且与正常 gen2 tree 字节一致，CLI exit1 empty stdout + `published=unknown windows_terminal=unknown`、allocator_leak=false，绝无自动重试/清理。普通 parent、case-insensitive source-contained output、真实 source/dest symlink、真实 hardlink count2、无 opt-in、Build、生产 fault flag 全拒绝；fixture 自身既有解析规则不放宽。Held-chain writer 独立两配置各6 outcome 及原 native private FS/Job custody 均通过。尚无 actual SUBST/cross-volume/hostile same-user 场景验收，故不扩大保证。
- 原 Linux Graph suite 40/40（8/8 steps、exit0、allocation sweep 原日志保留）。完整 Linux native Debug/ReleaseSafe 各219/220、Windows各218/220 (原 conditional skips)，各75/75 steps，既有 Graph/Draft/standalone writer/supervisor 真实进程；Web2114/2114。上一 test-only docs repeat 51708393165 本轮确认7/7。
- 下一步普通 Windows Graph Build/Bank bundle 通过同一 writer + source/candidate validation、实际独立 host 运行和 exact output，之后 production Windows Web runner/server 的 private root admission、terminal custody 与业务注册，其他 roles/Live/device/8h 和通用 shipping game 整合。完整 SME v1 仍 NOT_QUALIFIED。

## 2026-12-25 音源更新回执 UI harness 异步终态修复

- 普通 Windows Graph Save source candidate 原 51710648564 全绿；后续仅三份 ledger 文档的正式 b43c71c repeat [51714842290](https://github.com/in-dreaming/bugu/actions/runs/51714842290) 为 8/9，Web 2113/2114。唯一失败 `media-update-ui.unit.test.mjs:115:485` 意图验证未确认发布/回执/进程 custody 保留原请求，但在两个 real digest 与 terminal 回执实际完成前检查 pending.uncertain=undefined。独立正常 focused 1/1，原全文件 33/34（邻近 unknown-upload 过早读 null）；使用既有 test-only 80 ms real WebCrypto 延迟，原 focused 0/1 精确复现 undefined versus true。保留真实失败，不据此推断生产丢失 authority。
- 仅改该 UI 测试文件：以真实 mediaPreparing/polling/submitting 退役为等待条件，每个 file read/poll/authority refresh cut point 明确等待进入，五个未确认 terminal 模式各独立等待实际 POST 和 held response，再断言原 authority、原 pending identity、sessionStorage 保留 uncertain、一次 POST、无新 authority fetch。另新增真实第二次 archive SHA 已计算但 withheld 的受控测试：旧八 timer 结束时尚无 POST/pending，释放后真实处理进入 uncertain，原 authority 不变。无 production timeout、发布检查、digest 或产品源码修改。
- Exact source **28a14009db26f49459ed78183b47951ed315cf98 / tree 1b9f90144c81bbabf5c7b3cd5ac27276c2e7909f**；本地默认实际 media file 35/35，80 ms delayed 35/35（47/47 实际 digest calls completed；focused 2/2）。实际 [CI 51719343403](https://github.com/in-dreaming/bugu/actions/runs/51719343403) **9/9**，Web job 159881969038 **2115/2115**，0 fail/cancel/skip；Windows Graph save 两配置20/20 each，独立 custody 两配置通过，native Linux Debug/ReleaseSafe 各219/220、Windows Debug/ReleaseSafe 各218/220（原条件 skip，75/75 steps）。保留原始失败和所有验证日志。
- 当前仅 synthetic Web 测试 readiness 修复，不宣称 production Web (尤其 Windows) 或完整 SME v1 验收。早期高负载 draft-audition HTTP terminal timeout 仍独立 open。下一关键切片仍为 ordinary Windows native Build 安全发布并运行独立 host；原 identical-stem fixture 的 route causality 需额外验证实际 route/transition frames，若要证明可听作者修改则增加只改单个现有 layer gain 的受控 A/B。Windows host runner 原有 POSIX leaf/output guard 尚未适配，不能只用 Windows Build 当 Windows host 已通过。

## 2026-12-25 真实 Windows ordinary Graph Build → Bank bundle → 跨平台独立宿主

- 仅显式 ordinary Graph CLI `--windows-private-output v1 --operation build` 开启实际原 native compile/import/quality 与安全五文件发布；无 opt-in、其他 authored/overlay/sidechain roles 仍拒绝。复用 Save 与 Build 的 `WindowsInputGuard`，真实 NTFS held chain、protected source/plan relative ordinary identity + bytes，在 compile 后 staging 前、pre/post rename 核查；同一 private writer owner/DACL/full tree/no-clobber 与 rejected/published/unknown。独立读取实际 staged/final 五文件，exact prepared byte + inventory 后再次 `inspectVerified`（真实 compiled Bank.load、policy/script/provenance/manifest 绑定）。未放宽 POSIX writer 或产品拒绝条件。
- Exact source **467123530ac062b1dd73a859436f0c5cf35a9f27 / tree dbb19588c908b8ede7bb553d72a4cd23856329bf**，[CI 51725998228](https://github.com/in-dreaming/bugu/actions/runs/51725998228) **11/11 SUCCESS**。Windows native Debug159903673677/ReleaseSafe159903673523 各 **37/37**（11/11 build steps），合计74（20 原有 Init/Save/Undo cases + 17 实际 Build cases each）。raw → actual Init → retarget Save，与原 prior Linux saved fixture 27 files/7 dirs byte-exact；实际默认 Build、route A，实际保存 gain B（revision3/generation2、仅 dawn/layer-0 0→-12dB、所有原有媒体不变）→ read → route B。实际相同路线 A/B Bank 不同。真实 distinct B 碰撞 A 保留 staged B、A identity/bytes 不变；reserve/pre-rename 拒绝、真实 rename 后注入 postverify 故障 UNKNOWN（exit1/empty stdout、可见 B 文件完全一致、无自动重试/cleanup）；原 source/plan/authority/binary unchanged。真实 source/destination link、hardlink source/plan、stale plan、无 edge、普通 parent、inside source、unopted Build 均在 staging 前拒绝。不是 hostile same-user/admin/crash/cross-volume qualification。
- Linux native actual CLI 相同既有 fixture 编译三套五文件（default/A/B），A/B relocate 后由不同 native process 离线消费；独立 PCM Oracle 真实 route dawn→siege→dawn→pursuit，实际 transition onsets **96384, 192384, 288384**，两组各 **675584 samples**, 合计 **1351168**、0 mismatch。独立 oracle 验证实际 Bank/media/route/PCM（tol 0.00006）。因所有原 stems 同 bytes，单 gain A/B 另存是独立因果证据：两段 dawn 稳态 RMS ratio 0.251053994/0.251054159（理论 0.251188643；PCM16 量化），其他 siege/pursuit 稳态窗口逐 sample bit-identical；实际执行时刻不变。Worker joined/session closed/provider destroyed、0 leases/instances。Linux hosted job159903673646 14/14 build steps、A/B 2/2；本地 exact source 14/14、同样两组全部 bundle metadata、WAV、route/PCM metrics 与 hosted 相同。A/B Bank 各1282064 bytes，SHA A 7df6094bf016ab8d16878aa57b886fb20aed7b339d2503a8c3ebac3c2081a76c，B 4687862b2f8d5ecd235fa6bc64e511b26f06b05487c4098cb28389670ce27a9f；WAV SHA 3eb28811a28fd09bdac0c4f02e8b5719f038736a72b58053353e0137174dade4 / d468e94170df03d1c614d37805dddd0495f983d48b36a6f59d0db01de3f51034。
- 新 CI 独立 `graph-build-parity` job159906747132 比较三个实际 Build 的完整五文件 SHA256/bytes（3×5×2 Win configs，30/30），完整 native summary 和真实 gain saved source identity 亦一致；仅跨 job JSON metadata，不上传 media。Linux 独立宿主实际执行的包与 Windows Build 的完整 bundle 字节身份一致，**未执行 Windows 原生 host**，不称 Windows Runtime 已验收。原 Linux Graph suite40/40、8/8 steps exit0（真实分配失败点 sweep，原日志保留），native Linux219/220 each、Windows218/220 each（原 skip；75/75 steps），Web2115/2115；既有 private custody/graph 的真实 gate 未退化。上轮媒体 UI 测试正式 repeat51723301498 9/9。
- 下个阻塞：真实 Windows 普通 independent native host 的 acquired bundle reader、实际 private output 和明确 runtime vs publication terminal，之后生产 Web workspace/runner/server (pinned PE Job/unknown/registration)、其他 roles/Live/通用 shipping/设备/8h。完整 SME v1 仍 NOT_QUALIFIED。

## 2026-12-25 实际 Windows 普通 offline Runtime Host

- 显式 `sme-scene-graph-project-v3 --bundle ... --output-dir ... --windows-private-output v1` 只接 ordinary offline；未 opt-in、其他 roles、Windows held-loop witness 未开启。实际 held NTFS input/destination chain、flat 五文件 acquired ordinary (single link, no reparse) + **deny write/delete sharing**，用 narrow C synchronous exact read，不把同步 Win32 HANDLE 当 Zig overlapped file；绑定实际 file identity/bytes/inventory，运行与 pre/post private publication 重核。实际 Bank inspect/re-admission、原有 Host/Worker/Render、真实 route/receipt/cleanup 不重写。复用已有 private writer no-clobber/owner/DACL/full inventory/readback。Windows sink 引用已拥有的 artifact 缓冲，不额外复制 WAV，保留 8MiB 总导出字节 cap，原 allocator 指标明确只到 artifact 前，不称内存只占8MiB。原 POSIX 行为及其他模式不开放。
- **Runtime result、Worker/session custody、publication 三个终态独立。** known failed 也可发布 diagnostic report/artifacts（result=failed）但无可用 output.wav/output_sha256；若有 finite partial PCM 仅 diagnostic.wav，不能注册成功。未知 Worker custody 保留 backing、阻止发布，仅报告失败/清理状态；当前未知 Worker 路径为代码约束，未在 native host 实际注入 Worker 丢失，独立 Job/supervisor 之前已实测；合成故障仅在 test-only root，可见目录不意味着 release。
- Exact source **01b5cab8495a73e86e1d269d1e660788b8c073e4 / tree 76574f0c0e73867396721449cb08ce760a8a839c**，[CI 51735574803](https://github.com/in-dreaming/bugu/actions/runs/51735574803) **11/11 SUCCESS**。真实 Windows Debug159934322561/ReleaseSafe159934322367 17/17 build steps each（四个原生 executable），原 Save/Build37/37 each，新独立 native runtime host **18/18 each，36/36**。两配置实际从已编译真实 Windows A/B 重新定位完整 bundle，独立 CWD/PE 执行，Python 实际核对 report/manifest 全文件 hash/size、同一 Bank、Worker/session/provider cleanup、0 sample leases/live instances/dropped completion、实际 route transitions. 两配置 A/B output WAV hash 与独立 Linux host/oracle 完全一致，4/4 exact match；Bank bundle 原30/30、source gain identity 不变。实际 route dawn→siege→dawn→pursuit，onsets **96384,192384,288384**；A/B WAV SHA **3eb28811a28fd09bdac0c4f02e8b5719f038736a72b58053353e0137174dade4 / d468e94170df03d1c614d37805dddd0495f983d48b36a6f59d0db01de3f51034**；Linux oracle 实际两组 1,351,168 unique samples zero mismatch，Windows 是匹配这些 WAV 的四次真实运行，并非在 Windows 独立 oracle 再跑四次。实际 gain A/B 因果窗口和 transition 时刻同上轮，其他状态 bit-identical。Parity job159938959247 PASS。
- 真失败：复制 A、改变测试副本 Bank 最后一 byte 保留 nominal 五文件，实际 PayloadMismatch before Worker，`windows_runtime=failed windows_custody=none windows_publication=published` exit1 empty stdout、report/artifacts failed、无 output.wav 和 output_sha256；原 bundle 和失败副本保持字节。实际 B collision A，保留实际 B quarantine，A identity/bytes 不变；reserve/pre-rename reject，实际 rename 后验证故障 `windows_runtime=passed windows_custody=closed windows_publication=unknown` exit1 empty stdout，真实 B output 可见但绝不认证/自动重试/清理。实际 source/destination links、hardlink、missing/extra bundle、ordinary parent/inside source、无 opt-in、production fault flag 拒绝；真实外部 write-capable handle 在输入 Bank 上已打开时 native 源 capture 被拒绝，无 staging（未修改输入）。无 arbitrary same-user hostile/断电/跨卷承诺。
- Linux hosted actual host+oracle 2/2，以及同一个 real copied Bank PayloadMismatch 负例，旧 Linux report/artifacts failed 且 output.wav 0 frames 仍保留，不视为成功。Local exact 14/14 build，actual A/B 和 failure witness 一致（WAV hash/route/metrics 与上轮）；旧 `sme-scene-graph-bundle-v3-check sme-scene-graph-oracle-v3-check` 31/31,13/13 steps exit0。Local Windows crosslink 9/9 不冒充运行。常规 Linux219/220 each、Windows218/220 each 原 conditional skip，75/75 steps；Web2115/2115、原 custody/Graph gate green。前一轮 docs-only repeat51730696582 11/11。
- 下一步生产 Windows Web private workspace、pinned native PE runner + actual Job supervisor transport、正常业务拒绝/UNKNOWN quarantine/输出注册与浏览器真实 workflow；其余 roles/Live/通用 Fill+Layer/shipping device/8h 未闭。完整 SME v1 NOT_QUALIFIED。

## 2026-12-25 真实普通 Windows private native runner 生产入口

- 生产 `tools/sme_web_editor/runner.ts runChild` 仅显式可信 `WindowsRunnerContext` 允许 native Windows；普通 projectV3/runtimeV3 固定 PE pin、canonical drive path、已注册 input/plan root 或本 operation、fresh direct output；adapter 自动为已支持的 native write/runtime 加 private-output opt-in；禁止任意角色/参数/故障注入。现有 Linux process-group 执行与 Linux Web 服务路径不放宽，**server.ts 仍明确 Linux-only；未开启 production Windows HTTP/browser/其他 role/Live**。
- 新 private supervisor 编译形态与 standalone transport 共享真实 Job process/terminal，拒绝旧启动接口，实际 supervisor self SHA + child PE pin、held real NTFS root/operation ancestry + native ID 绑定、同名替换不接受；native root/child fresh protected DACL、relative exclusive protected stdout/stderr；native non-intrusive bounded workRoot scan 验证实际 private regular single-link inventory/owner/DACL/depth/entries/bytes（8,192 entries/24 depth、最多256MiB）且 transient scan handle 允许 native rename，不放宽 held ancestor；独立 runtime/custody/publication 三终态。Normal business exit1 已知清理可重试；仅可信 preflight no-child/no-logs 的 rejected 终态不锁 owner；未知 process poison context，已知 process closure 但 publication unknown 单独标记并隔离该操作，不能注册/重试。限定 trusted local Node/PE、cooperating writers，不宣称 hostile same-user/admin 或 Windows 全文件系统 CAS。Native worker 环境不继承任意父变量，实际 synthetic secret absent/TEMP=CWD。
- 首 candidate **4476f01 / tree a38c97ca** [51741943442](https://github.com/in-dreaming/bugu/actions/runs/51741943442)：两 Windows 实际 provision root+operation 后 workspace scan 拒绝，均未启动首个 child（现有 Save37/Host18 each 通过）；Linux Web 2122/2123 唯一真实 kit static imports closure 缺 newly imported windows_runner.ts，local full 同样失败；仅增加 windows_runner.ts/windows_supervisor.mjs 到 Linux kit source allowlist，不添加 PE 或 Windows kit，focused14/14。第二 candidate **beecdf3 / tree 90328ff9** [51743629731](https://github.com/in-dreaming/bugu/actions/runs/51743629731) 实际独立两配置探针精确定位 empty acquired private root `ReOpenFile` 返回 ERROR_ACCESS_DENIED=5；没有放宽 ACL。修为从 held actual parent 相对取得 monitor list/read handle、核对原 root ID/private policy，保持原 held root 的最小权限；最终独立 root/child scan 两配置各2/2，0 entry/0 bytes→1 entry/0 bytes。
- Exact qualified **576bd17475ae6ea5657362e7d201af18bfc98fc6 / tree e1a1bc037ff14e40f8044556600cd1a1f827cd42**，[CI 51744118933](https://github.com/in-dreaming/bugu/actions/runs/51744118933) **11/11 PASS**。Windows Debug159961657740/ReleaseSafe159961658059 原 actual Save37/Host18 各55/55、17/17 native build steps；新 private runner **27/27 each=54/54**，20 production runChild 场景（含拒绝）+7 trusted raw private transport 场景 each。实际 Node production runChild → native read/preview → Build A → relocated real native Runtime render A → Save gain → read/Build B/render B；实际四 WAV 与先前 native Windows 和 Linux independent oracle 输出 SHA 完全一致（A 3eb28811a28fd09bdac0c4f02e8b5719f038736a72b58053353e0137174dade4，B d468e94170df03d1c614d37805dddd0495f983d48b36a6f59d0db01de3f51034），真实 route/frames/retirement、完整 artifact hashes、源/plan/既有 logs 不变。此为额外4次实际运行的 hash parity，不把 unique Linux oracle 1351168 samples 重乘。原 Graph Bundle parity30/30/Host WAV4/4 保持。
- 实际 stale plan 正常 exit1→process_failed、custody clear、正常重新 read；真实坏 Bank 已知失败 diagnostic，不注册 WAV；实际同名新 private op ID 替换拒绝（native no child/no logs），log collision/role/fault flag/越界输出/无 context 拒绝。真实 lower 8192-byte work cap 两配置，Debug native worker 被 Job 终止 exit2816；ReleaseSafe worker 真正 exit0 但最终预算 scan 拒绝，不认作成功；两者 process custody 已确认、publication unknown 隔离本 op，不能复用。Raw private trusted transport: actual 环境隔离、cancel/timeout/log cap/descendant、supervisor terminal lost 即使 worker valid-looking output/exit0 仍 unknown，真实独立 watcher 证实退出/无关 sibling 存活；真实 fault-only Host rename 后 unknown，supervisor 正常 exit1 active0、publishEligible=false，B WAV 可见且正确仍无成功认证。Production role 不准注入该 fault；actual raw evidence 用同一 private transport，不冒称生产 role injection。
- Web **2123/2123** (8 new tests)，本地 focused safety/private runner 29/29、kit14/14；旧 native Linux219/220 each、Windows218/220 each（原条件 skip，75/75 steps），原 custody/private writer green，新 scan probe Windows O0 159961658057/O2 159961657879 各2/2。C 本地 private/standalone/worker O0/O2 交叉链接（非 native 实跑），实际 hosted PE 另行真实运行。上轮 docs-only51739254555 11/11。
- 下一阻塞：生产 Windows Web 的 Node-created receipts/receipt staging/plan/capture/operation tree 必须 native private 文件服务（现 POSIX mode/rename 不等于 Windows DACL，已验证 private ACE 不继承）；真正 HTTP server explicit ordinary mode、启动/工作区/进程 terminal/registration/浏览器、其他 roles/Live。不要因 runner path 已验证开启所有 HTTP 功能。本轮私有 scanner 实际包括 workRoot、operation、native logs、native nested output；Node plan/receipt/capture 仍未接入。完整 SME v1 NOT_QUALIFIED。
