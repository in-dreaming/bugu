# SME v1 技术债闭环

当前发布资格：**NOT_QUALIFIED**。以 [current-status.md](current-status.md) 与 [current-capabilities.json](current-capabilities.json) 记录的逐项证据为准；原有 27 个 epic 的正式状态不由本清单覆盖。

原则：优先消除真实产品使用中的阻塞，不反复优化已具备证据的旧性能路径。改动先以最小可复现用例证实问题，再通过真实 public entry 验证独立输出和所有权生命周期。已有 bounded profile 的正反例都保留。拒绝非法内容的测试通过不表示合法内容具备播放能力。每项关闭必须记录源码 commit/tree、固定输入、运行环境及命令、可检查的实际结果、残留边界。

| 优先级 | 技术债 | 关闭依据（不是仅代码存在） |
| --- | --- | --- |
| P0 | 组合 runtime，Cue + 非零 Fill + streaming + overlay / sidechain | 同 Bank 的 absent/A/B；独立按源游标对比每 hop PCM；长 Fill 的 rolling 供给和实际执行/取消收据；正常 direct edge 不回归；连续 overlap 按 hop 独立验证，而非放宽 direct gate。 |
| P0 | 游戏事件事务 | 同步联合 ingress、明确 occurrence 去重、冲突/过时拒绝及跨 boundary 重试已实测；真实 target prepare failure 的早/晚可见切点已实测：未执行 accent 取消、已执行 accent 自然退役，旧 return 不执行；反向 overlay async failure、实际 ingress credit 耗尽 rollback 和精确同帧取消竞争仍开放。不能将同步成功视为两个 Render 结果全有/全无。 |
| P0 | 动态 vertical layer 与 graph | 显式 accepted-only 单参数 + direct fade + Stinger/Sidechain 独立 stems、源冻结/同值目标重投、实际 PCM/关闭通过；仍需 held carry、多参数、Fill+gain、通用 graph authoring 与宿主，不将新 bounded profile 当完整 vertical layer。 |
| P0 | 通用作者到宿主路径 | 既有 bounded Authored Timing 同一项目真实 Cue A/B → Save As/Build → HTTP runtime ZIP → 独立 offline host 实际 PCM 已通过；仍需新建任意受支持形态项目、import、编辑 Fill/layers、通用 preview/undo/redo、shipping game 宿主。明确 supported shape，不能通过切换 demo 专属硬编码 profile 假装通用。 |
| P1 | Runtime profile 统一 | 从每个既有真实实现中提取可执行契约，决定哪些组合可共用，旧 API 兼容或明确迁移，运行时按实际 Bank 能力选择；统一 debug/诊断，减少 duplicated admission；不先改 full_runtime flag。 |
| P1 | Windows 原生路径/媒体 | E: 路径、Unicode/空格、异步读取正常及失败收据；Windows x64 实机 native author/media/runtime 回归，不以 Linux 或 cross-link 代替。 |
| P1 | 进程托管及文件安全 | native Windows Job Object 控制断连/父子退出/超时/正常终止及无关进程存活；private DACL/owner/reparse/identity 校验；同卷 fresh directory 原子发布，禁止无资格覆盖和路径逃逸。 |
| P1 | Live 与 replay | saved WAV 与 native Live 两条入口真实身份；新进程重放各合格组合、严格因果/错误模式、篡改拒绝；跨平台 replay 及存在非确定性差异的明确上报。 |
| P1 | 设备与健壮性 | 实际音频后端、pause/resume/device loss/close、布局一致性；8 小时实际运行未发生 underrun、泄漏或控制卡死，保存明确输出与测量。 |
| P1 | 基线和 CI | 从 clean clone 可获得规定合成 fixtures，精确 pin 的 Zig/Node 与 submodules；Linux/Windows 独立 CI、ReleaseSafe / Debug 入口均可复跑；未执行不标 PASS。保留原 goldens，不以替代重建绕过。 |
| P2 | 产品交付与迁移 | SDK 示例、可安装包、Bank/schema 版本迁移、诊断与限制文档，真实用户项目走通；对照原 27 个 release epic 独立验收并注明未覆盖项。 |

## 组合实现约束

- Planner 已经能构建 Fill entry/tail/stop 及 target entry，但现有 direct projection 认证单个无 Fill 的 source→target fade；旧 rolling Fill lowering 是零 overlap、一次性发布整个 phase block，不能直接继承为 continuous 方案。
- 首先让 **显式 mixed hard-cut Fill** 与其他 direct fade 共享现有 Control/Worker/Render 及请求-owned PCM。长桥必须实际滚动补给，不扩大环形缓存掩盖供给问题。主状态只在 target-entry 的 acquired receipt 提交，不在第一个 Fill 进入时提交。
- 后续 continuous Fill 要对每个 hop 的 overlap / source-tail 及 target head 单独证明，以及明确已执行 phase 前缀、当前物理组、未来 suffix 的取消/回滚。未来尚未播放的 Fill 尾部不能被当前 live-source 的 readiness 冒充；需要独立 window ownership 和 deadline/fault 处理。Render 仍只执行已准备的无锁无分配命令；计划或预计 PCM 不算执行。
- 每个能力切片都对比旧 profile 的拒绝行为、资源归还以及真实数据。独立 authored bridge（而非仅重播 source bar）已在一个 real compiler + PCM + phase receipt 的 bounded hard-cut profile 验证；短 full-span 连续 per-hop（不重叠两线性淡化、独立源/Fill/target proof）也已通过；仍需长 rolling continuous、通用图、通用 authoring 与 shipping host。

## native null-device 稳定性（12-24 新证据）

- 发布仅恢复 Opus 原始许可 fixture，未发布 shipping graph 实验。旧公开树及实验候选都出现实际 stream_underrun；一次 3-edge 实际 PCM/收据/close 通过不能证明可重复。优先测量真实 active layer 的最早耗尽帧、排队/Worker开始完成、Control接纳、Render可见时间点；验证 upcoming source 与 active source 的优先级、避免已完成的紧迫 job 等待下一次无关 decode，保留真实失败和准确设备账目。不得扩大 ring 或放松 cue/PCM oracle 来伪造稳定。独立实际生产 non-test 路径、Debug/ReleaseSafe/Linux、Windows 和系统音频仍需区分。

## clean-clone 与 CI 入口（12-24）
- 20 个漏提交的原始 CC0 Bank/analytic WAV fixtures 已按现有 SHA 恢复；45 个既有路径 hash 校验，native Linux Debug 204/205（1 原条件 skip），Linux Web 隔离 2110/2110。保留初次 Media 编译失败及并行全量 Web 3 个失败；隔离重跑通过不抹除历史。
- 新增固定工具、submodule、receipt 的可复跑 baseline runner 和 CI 定义。使用实际 hosted job 收据核对 Windows native 和 ReleaseSafe，当前 Web launcher 仍为 Linux ELF/POSIX，Windows Web 属于后续真正平台移植 gate。独立 release CI、完整组合/设备/8h/用户项目仍开放。

## 首次跨平台 CI 实际闭环（12-24）
- 首次 CI Windows 两种配置各 13 失败；Linux 两配置含 Web 均过。独立验证分支修复 exact LF fixture 和 Zig0.16 Threaded no-follow 异步 handle metadata（保持原路径与 reparse guard、custom Io 不变），新 helper 实际读与 EOF/ReadAt、原 author/media 回归实跑。
- Hosted run 51566313984 五项独立 jobs 全过：Linux Debug/ReleaseSafe 各206/207（1原有 skip），Windows 各205/207（2原有 skip），Linux Web2110/2110。这关闭当前命名 native baseline 的跨平台失败；Windows drive/Unicode/space 路径、PE/Job Object Web launcher、DACL/文件身份、物理设备/Live/8h 及未覆盖 profile 的独立 gate 仍不得标 PASS。

## Windows 只读 author draft 路径（12-24）
- Native drive-rooted parser / no-follow acquired-directory check、中文/空格路径和独立 plan、实际 revision2/stale/链接拒绝及中间目录 media 回归在 Windows 和 Linux Debug/ReleaseSafe 通过。新增 13 条只读 draft suite 进常规 native baseline；实际 hosted 51586067997 五 jobs 全过，Linux 219/220、Windows 218/220（原条件 skip），Web2110/2110。
- Windows 测试调用 `web.execute` 而非 PE 子进程，E: 是解析测试，实际 hosted filesystem 在 D:；下一 gate 用独立 CWD、真实 Unicode/space argv 启动 exact PE，验证 stdout bytes/exit/输入身份。Graph V3 与其他 native 绝对 path、PE/Job Object、private DACL/owner/同卷 fresh publication 仍开放。不得因只读 adapter 通过而打开 native write 或 Windows Web 支持。

## 只读 native draft 实际进程 gate（12-24）
- 关闭前一轮只编译 PE 未启动的验证债：fresh install、独立 CWD、真实 Windows D: Unicode/space argv 和 Linux POSIX，四个 hosted native jobs 共32次实际 CLI（8次成功输出3169字节跨平台严格相同，24次拒绝 exit2/empty stdout），22输入文件 hash/目录/链接 inventory 保留，CI 5/5。
- 不将 Python 测试宿主等同于 production Web launcher；下一独立 gate 复用已验证的 native path 约束到 Graph V3 等实际入口，随后 real Job Object lifecycle/security/Windows Web；仍需完整 runtime 组合、设备及 release 验收。

## 普通 Graph V3 只读路径与历史回放（12-24）
- 共用 native 盘符 parser/walker，Graph 自身 acquired directory kind 检查；Linux 真正 init/save 后的 authority/journal/origin/retained 文件 gen1/rev2，Windows D: 真实 read/apply/preview/undo，50个 process 严格通过（16正/34负，6个 Windows 写入拒绝）。第一 CI 行为通过但 manifest CRLF identity 失败，修复 -text+exact SHA 后实际 CI 51632246772 五项全过，27个项目文件及输出跨平台字节完全相同。
- 现有 Linux Graph V3 全量40/40，保留写路径回归。只关闭普通只读 CLI 路径与实际历史 replay gate；不授予 Windows init/save/build、Job Object/其他 authored role、DACL/private output、Web 及 release gate。

### 2026-12-24 Job Object 独立 Windows gate
- 原生 Windows 2022 O0/O2 实际 28 个生命周期场景及2个 handle balance 通过，最终候选 f2356451、[CI 51646201443](https://github.com/in-dreaming/bugu/actions/runs/51646201443) 7/7；前两次失败保留。真实 last-job-close 终止进程可为 exit0，独立 ready/stop/done 和实际 handle/descendant 证明回收，不能用 exit0 判定任务成功。冷进程46→58（首个 sibling 前一次性12，根因未定），显式 ledger 每轮0，暖轮58→58、逐场景65，仅 sibling 7 个显式 handles；不外推至长期泄漏。
- 仍需 production PE supervisor 的独立 terminal receipt/control disconnect、partial output quarantine、Windows path/DACL/owner/identity、fresh publication 同卷 no-clobber；不打开 Windows Web/Graph 写入。保留既有 Linux 策略。其后继续 shipping underrun、held Layer、通用 author→game host、Live、设备/8h 及 release gates。

### 2026-12-24 Windows supervisor transport
- 已实跑实际 pinned PE + Node transport（Graph read/stale/retry、argv、native wrong pin、取消/EOF/deadline、combined cap、worker-first、supervisor lost），22 场景/6 watcher，候选 6a1f7d2 [CI 51665557417](https://github.com/in-dreaming/bugu/actions/runs/51665557417) 7/7；失去 supervisor terminal 的真实 worker exit0 + valid-looking stdout 仍 custody_unknown，禁止 publication。正常 exit1 保留正常已知拒绝语义，可重试。首次两个 Windows job 9/11 因 test-only descendant stdout witness 不正确，改独立 ready event 回执，保留原失败。
- 仍开放 production server/workspace/runner integration、workRoot monitor、Windows private ancestor DACL/owner/reparse/identity/same-volume no-clobber publication，Live 路径另有 POSIX 配置，不得一起开启。独立 native supervisor 对可信路径执行，不宣称对 hostile worker 安全或完整 v1 通过。优先实际 private filesystem 与发布契约，然后 production 路由、shipping underrun、动态 Layer、通用 author→game host、设备/8h。

### 2026-12-24 Windows 私有文件系统 independent gate
- 实际 Windows NTFS 两配置各14场景，28/28，[CI 51680379056](https://github.com/in-dreaming/bugu/actions/runs/51680379056) 7/7，source 78714be6；真实 owner/DACL 从创建即设置、持有 parent 不允许 DELETE open、native relative no-clobber 同卷 rename 后 payload/子目录/文件身份及私有权限/字节保持，已有目录及文件目标不被覆盖，软/硬/悬空链接和错误身份/宽 DACL 负例通过。前两次真实 rename error87、32 保留，改 native call + least-required destination desired access，未放宽权限/share 拒绝。
- 待将 actual Zig writer/Graph 保存出口通过此 primitive 和全部 tree custody 真实集成，Windows 祖先路径、private workspace policy、full inventory、未知 publication quarantine 与生产 Web route integration，保持现有 Linux 及 Windows write deny 直到真实验收；再推进 runtime shipping underrun、Layer、通用 author→host、Live/device/8h/完整 release。

### 2026-12-25 Windows Zig 私有整树 writer
- 实际 native Windows Debug/ReleaseSafe 4 jobs，每组6 outcomes 共24/24，真实 prior saved Graph 27 files/7 dirs 逐项 private owner/DACL/identity/exact bytes + full inventory pre/post。真实 rename 后故障明确 UNKNOWN，独立检查目标保留、源不变，no retry/cleanup；不同 candidate collision 不覆盖。实际 published Graph read/undo 4/4、跨配置 exact JSON。候选 75ada72a [CI 51695928780](https://github.com/in-dreaming/bugu/actions/runs/51695928780) 7/7，通过后的原失败记录仍保留。
- 待接真正 State.publish compile/save/semantic replay+parent/source separation 与 typed CLI terminal；Windows init/save/build 和 production Web 仍拒绝，不把复制 prior Graph 当实际作者编辑保存。本轮没有改变 Linux writer、runtime 或 release qualification。

### 2026-12-25 Web 试听 harness 同步
- 晋级 docs-only repeat 51699648139 Web 2112/2113，其余6项绿；受控 digest hold 重现原六个 timer barrier 假设错误。改测试等待实际 verification retirement；focused10/10，完整 hosted [51703842640](https://github.com/in-dreaming/bugu/actions/runs/51703842640) 7/7、Web2114/2114（source f8e31d1），无 production source 修改。
- Local full 2108/2114，六个 HTTP synthetic mock terminal timeout，与此次改动文件无关，隔离整个 HTTP46/46。保留负载/超时技术债，不声称已定位根因。继续实际 Graph State.publish，Windows Web/Live/device/8h/full release 仍 open。

### 2026-12-25 真实 Windows 普通 Graph Init/Save
- 真实 opt-in native CLI Init/edit/Save/Undo-save、实际 PE 40/40，retained source/authority/journal 逐级私有持有，Windows 与 Linux 真正保存 fixture 27 files/7 dirs 一致；实际 distinct collision/pre-rename/rename 后 UNKNOWN 及源/plan/路径/真实 reparse/hardlink 负例均过。原 Linux Graph40/40，完整 [CI 51710648564](https://github.com/in-dreaming/bugu/actions/runs/51710648564) 9/9、Web2114/2114；source 3d2d998。
- 仅 explicit ordinary `provision-private-root`/`init/save`，Build/其他 authored roles/unopted Windows write 仍拒绝。待实际 Bank bundle Build 安全发布、独立 host 运行、production Web workspace+process terminal+registration 和 Live，shipping runtime/设备/8h/full release。Provision collision 保守 UNKNOWN；非 hostile same-user/cross-volume/crash durability。

### 2026-12-25 音源更新 UI 测试同步
- b43c71c docs-only repeat 51714842290 8/9，Web 2113/2114；旧八 timer 在实际 WebCrypto 未返回时误读 pending，80 ms test-only digest 延迟精确复现 0/1。只修 synthetic test harness：真实提交/终态退役、五类 custody/receipt/publication 不确定性，新增 controlled real digest hold；默认及 delayed media file 各35/35、全量 [51719343403](https://github.com/in-dreaming/bugu/actions/runs/51719343403) 9/9，Web2115/2115（source 28a14009）。生产代码和拒绝条件不变。
- 原 HTTP 模拟终态超时仍 open；Windows Build/独立 host/生产 Web、其他 roles、shipping runtime、Live/device/8h/full SME 未完成。不能将旧全相同 stem fixture 的 PCM parity 直接当 route 因果证明。

### 2026-12-25 普通 Windows Graph Build 安全发布 + 独立宿主
- 实际 Windows Save/Build 37/37 each、74/74，两套真实 gain A/B 用同一已有 media，三套完整 5-file bundle 与实际 Linux Build 严格 30/30 SHA/bytes，完整 receipt 相同。[CI 51725998228](https://github.com/in-dreaming/bugu/actions/runs/51725998228) 11/11、Web2115/2115、原 Linux Graph40/40；source 46712353。独立 Linux host + oracle 两组 1,351,168 PCM samples zero mismatch，实际三跳 96384/192384/288384，-12dB 仅 dawn 两段生效，其余 stable windows bit-identical，真实 cleanup。Windows Build 真正复用私有 writer、Bank semantic reopen、source/plan checks 与 UNKNOWN/冲突保留，未放宽旧角色/无 opt-in。
- Windows 原生 host 仍未通过（其 leaf reader/0700 output guard 属 POSIX）。下一切片用 held input capability/private output 独立接通真实 Windows offline runtime；不得从 byte parity 推断 Windows 播放，通过实际 PCM/route/custody/失败门槛。生产 Web、其他 roles、shipping/Live/device/8h/full release 仍开放。

### 2026-12-25 真实 Windows 普通 offline Runtime Host
- Native Host 两配置18/18 each，实际 A/B 4 WAV SHA 与独立 Linux PCM oracle 完全一致；原 Init/Save/Build74/74、bundle30/30、Web2115/2115，[CI51735574803](https://github.com/in-dreaming/bugu/actions/runs/51735574803) 11/11；source 01b5cab8。真实 held ordinary 输入拒绝写入/删除 sharing、五文件身份/bytes、private writer no-clobber，三终态独立。实际坏 Bank failure diagnostic 不提供可用 output.wav/成功回执；真实 postrename UNKNOWN 即使可见有效 B 仍 exit1，禁止注册/重试/删除。Linux 原有 failed diagnostic 保持，旧 bundle/oracle31/31。
- 仅 explicit ordinary offline host，未开启其他 roles/Windows Web；unknown worker custody 不发布是代码约束，未在本 native host 注入 Worker 丢失（之前 standalone supervisor custody 已实测）。下一步 production Windows private workspace + PE runner/Job transport + real server publication/registration，之后 Live/device/8h/shipping 完整 gate。

### 2026-12-25 生产普通 Windows private native runner
- 实际 production runChild + private native supervisor 两配置27/27 each（54/54，20生产路径+7 trusted raw 进程场景），真实 A/B Save/Build/Runtime 四 WAV 与 native host/Linux Oracle exact；真实 DACL 原子创建 workspace/logs、held ancestor/operation identity、workRoot monitor、normal/unknown/cancel/文件发布分别判定。[CI51744118933](https://github.com/in-dreaming/bugu/actions/runs/51744118933) 11/11、Web2123/2123，source576bd174。首轮 Linux kit import 和 Windows scanner 拒绝、第二轮 root ReOpenFile error5 均保留；relative acquired parent list handle 修复 actual probe4/4，不放宽 ACL。
- 仍未开启 production HTTP/Windows browser/其他角色，Node receipt/plan/capture/temp 不能依赖 POSIX mode 或不继承的 private ACE。下一真实 server 路径必须原生受控私有创建/读写/receipt 发布/身份检查、明确普通 role mode、registration only verified terminal。其他 runtime/Live/device/8h/full SME 未闭。
