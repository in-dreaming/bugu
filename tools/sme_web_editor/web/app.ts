import {AuthoredTimingBuffer,renderAuthoredTimingTable} from './authored_timing_table.js';
import {isFixedMeter} from '../fixed_meter.ts';
import {sameConstantTempo} from '../constant_tempo.ts';
import { isRuntimeTimelineReview, runtimeTimelineMatchesSession } from '../runtime_timeline_contract.ts';
import type { RuntimeTimelineReview } from '../runtime_timeline_contract.ts';
import { createRuntimeTimelineView } from './runtime_timeline.js';
import type { RuntimeTimelineView } from './runtime_timeline.js';
import { isBuildQualityReview } from '../quality_contract.ts';
import type { BuildQualityReview, QualityMetric, QualityStageReview } from '../quality_contract.ts';
import { mountMediaCatalog } from './media_catalog.js';
import type { MediaCatalogHandle } from './media_catalog.js';
import { mountWavPreparation, type PreparedDestination, type PreparationTarget } from './wav_preparation.js';
import { RouteAudition } from './route_audition.js';
import { mountSourceWaveform } from './source_waveform.js';
import type { SourceWaveformHandle } from './source_waveform.js';
import { mountGraphCanvas } from './graph_canvas.js';
import type { GraphCanvasHandle } from './graph_canvas.js';
import { LivePlayer } from './live.js';
import { GraphEdgeLivePlayer } from './graph_edge_live.js';
import type { GraphEdgeLiveIdentity } from './graph_edge_live.js';
import type { LiveIdentity } from './live.js';
import { canResubmitPending } from './recovery.js';
import type { DraftV3, Artifact, Bootstrap, Command, Diagnostic, Layer, OperationKind, OperationSnapshot, RecoverySnapshot, SessionSnapshot, PortableExport, RuntimeExport, SetExitCueCommand } from '../contracts.ts';

type NoticeTone = 'success' | 'warning' | 'error';
type LogEntry = Diagnostic & { severity: 'info' | 'warning' | 'error'; time: string };
type Selection = { sceneId: string; sceneName: string; layer: Layer };
type CreateProfile = 'recipe' | 'graph-v3' | 'graph-cue-v3';
type Pending = {
  kind: OperationKind;
  serverInstanceId?: string;
  requestId: string;
  path: string;
  body: Record<string, unknown>;
  operationId: string | null;
  phase: string;
  cancellable: boolean;
  cancelRequested: boolean;
  uncertain: boolean;
};

const STORAGE = { token: 'bugu.editor.token', session: 'bugu.editor.session', pending: 'bugu.editor.pending', live: 'bugu.editor.live', graphLive: 'bugu.editor.graph-edge-live' };
const COLORS = ['#a6ddc1', '#a5c7f3', '#c3b2ec', '#e8bd88'];
let stingerTriggerFrame = 32768;
const MAX_WAV_BYTES = 8 * 1024 * 1024;
const OP_NAMES: Record<OperationKind, string> = { 'authored-init':'创建作者编辑副本', 'inspect-runtime': '检查执行时间线', 'inspect-build': '检查构建质量', 'prepare-wav': 'WAV 预处理', 'restore-preparation': '恢复 WAV 预处理', 'check-stems': '检查音源', 'graph-edge-live': '普通 V3 单转场实时预览', 'initial-live': '实时初始状态', open: '打开项目', command: '应用编辑', validate: '验证项目', 'save-as': '另存新分支', checkpoint: '创建继续编辑副本', 'media-update': '更新音源并创建副本', 'stinger-checkpoint': '创建 Stinger 继续编辑副本', 'stinger-sidechain-attach': '添加音乐侧链并创建副本', 'stinger-media-replace': '替换 Stinger 音效并创建副本', 'stinger-attach': '添加 Stinger 并创建副本', build: '构建试听', 'draft-audition': '试听当前草稿', create: '创建项目', 'runtime-export': '导出运行资源包', export: '导出项目包', import: '导入项目包' };
const PHASE_NAMES: Record<string, string> = {
  'checking-stems': '原生核验音源', preflight: '原生核验音源',
  admitting: '登记操作', creating: '生成场景项目', inspecting: '核对场景包', 'checking-artifacts': '核对 WAV 与运行回执',
  queued: '等待引擎', preparing: '准备私有工作副本', capture: '核对原项目', preview: '重放文档事务',
  replay: '重放文档事务', edit: '应用配器编辑', validate: '验证项目', validating: '验证项目',
  save: '保存私有副本', saving: '保存私有副本', publish: '发布新分支', publishing: '发布新分支',
  build: '构建场景', building: '构建场景', render: '运行并生成 WAV', rendering: '运行并生成 WAV',
  runtime: '运行并生成 WAV', inspect: '核对构建结果', create: '生成场景项目', opening: '打开项目',
  export: '打包项目与 WAV', packaging: '打包项目与 WAV', complete: '已完成', completed: '已完成', failed: '操作失败', cancelled: '已取消', cancelling: '正在取消',
};

function element<T extends HTMLElement>(id: string): T {
  const result = document.getElementById(id);
  if (!result) throw new Error(`缺少界面元素：${id}`);
  return result as T;
}
function node<K extends keyof HTMLElementTagNameMap>(tag: K, className = '', text = ''): HTMLElementTagNameMap[K] {
  const result = document.createElement(tag);
  if (className) result.className = className;
  if (text) result.textContent = text;
  return result;
}
const ui = {
  projects: element<HTMLSelectElement>('project-select'), open: element<HTMLButtonElement>('open-project'),
  close: element<HTMLButtonElement>('close-project'), newProject: element<HTMLButtonElement>('new-project'),
  undo: element<HTMLButtonElement>('undo'), redo: element<HTMLButtonElement>('redo'),
  validate: element<HTMLButtonElement>('validate'), save: element<HTMLButtonElement>('save-as'),
  build: element<HTMLButtonElement>('build'), draftAudition: element<HTMLButtonElement>('draft-audition'), swap: element<HTMLButtonElement>('swap'), exchange: element<HTMLButtonElement>('exchange'),
  clear: element<HTMLButtonElement>('clear-selection'), grid: element('scene-grid'), empty: element('empty-state'),
  notice: element('notice'), noticeText: element('notice-text'), retry: element<HTMLButtonElement>('retry-operation'),
  connection: element('connection-status'), opPanel: element('operation-panel'), opTitle: element('operation-title'),
  opDescription: element('operation-description'), cancelOp: element<HTMLButtonElement>('cancel-operation'),
  confirm: element<HTMLDialogElement>('confirm-dialog'), saveDialog: element<HTMLDialogElement>('save-dialog'),
  saveForm: element<HTMLFormElement>('save-form'), saveName: element<HTMLInputElement>('save-name'),
  createDialog: element<HTMLDialogElement>('create-dialog'), createForm: element<HTMLFormElement>('create-form'),
  createName: element<HTMLInputElement>('create-name'), recipes: element<HTMLSelectElement>('recipe-select'),
  createProfile: element<HTMLSelectElement>('create-profile'), createSubmit: element<HTMLButtonElement>('confirm-create'),
  audio: element<HTMLAudioElement>('audio-player'), stop: element<HTMLButtonElement>('stop-audio'),
  audioProgress: element<HTMLProgressElement>('audio-progress'), audioArt: element('audio-art'),
};
const checkpointDialog = element<HTMLDialogElement>('checkpoint-dialog');
const sidechainDialog = element<HTMLDialogElement>('stinger-sidechain-dialog');
let sidechainBinding: { epoch: number; document: string } | null = null;
function isAuthoredTiming(d:DraftV3):boolean{return d.authored_timing_edit?.schema==='bugu.sme.authored-timing-edit/v1'&&!!d.authored_timing&&!Object.keys(d).some(k=>k.startsWith('constant_tempo')||k.startsWith('fixed_meter'))&&!d.cue_timing;}
let authoredBuffer:AuthoredTimingBuffer|null=null;
let authoredInitReading=false,authoredInitReadEpoch=0;
let authoredInitSource:{instanceId:string;projectId:string;policyPath:string;projectSha256:string;policySha256:string}|null=null;
function renderAuthoredTable():void {const host=element('authored-timing-table');const d=session?.draft;host.hidden=!d||d.schema!=='bugu.sme.web-draft/v3'||!isAuthoredTiming(d);if(host.hidden){host.replaceChildren();authoredBuffer=null;return;}if(!d||d.schema!=='bugu.sme.web-draft/v3'||!d.authored_timing)return;const identity=draftDocumentIdentity(session);if(!authoredBuffer||authoredBuffer.identity!==identity)authoredBuffer=new AuthoredTimingBuffer(identity,d.authored_timing);renderAuthoredTimingTable(host,authoredBuffer,()=>draftDocumentIdentity(session),async timing=>{await sendCommand({type:'set-authored-timing',timing,expectedSourceSha256:d.draft_sha256,expectedPolicySha256:d.policy_sha256},()=>draftDocumentIdentity(session)===identity);},isBusy()||bootstrap?.capabilities.authoredTimingEditV1!==true);}
function usesConstantSidechain(draft: DraftV3): boolean {
  return draft.constant_tempo_stinger_sidechain_edit !== undefined || Boolean(draft.constant_tempo && draft.fixed_sidechain);
}
function isConstantSidechain(draft: DraftV3): boolean {
  const m = draft.constant_tempo_stinger_sidechain_edit;
  return Boolean(m && typeof m === 'object' && !Array.isArray(m) && Object.keys(m).length === 1 && m.schema === 'bugu.sme.constant-tempo-stinger-sidechain-edit/v1'
    && sameConstantTempo(draft.constant_tempo, draft.constant_tempo) && draft.stinger_overlay && draft.fixed_sidechain
    && !draft.cue_timing && !usesFixedMeter(draft) && !draft.constant_tempo_stinger_edit && !draft.constant_tempo_stinger_arrangement);
}
function canEditConstantSidechain(draft: DraftV3): boolean { return isConstantSidechain(draft) && bootstrap?.capabilities.constantTempoStingerSidechainEditV1 === true; }
function sidechainAttachProblem(): string | null {
  const d = session?.draft;
  if (bootstrap?.capabilities.constantTempoStingerSidechainAttachV1 !== true) return '本机未启用独立恒定 BPM Stinger 侧链副本工具。';
  if (!d || d.schema !== 'bugu.sme.web-draft/v3' || !isConstantTempoStinger(d)) return '仅支持已有 Stinger、尚无侧链的恒定 BPM 项目。';
  if (!session?.saved || d.dirty !== false || d.source_dirty !== false || d.history_dirty !== false || session.actionCount !== 0 || routeAudition.selection()?.mode === 'custom') return '请先保存干净项目，清空临时路线；不能携带待应用操作。';
  if (![d.draft_sha256, d.plan_sha256].every(h => /^[a-f0-9]{64}$/.test(h))) return '当前草稿身份不完整，请重新打开项目。';
  return null;
}
function dismissSidechain(): void { sidechainBinding = null; sidechainDialog.close(); render(); }
function showSidechain(): void {
  if (sidechainAttachProblem() || isBusy() || !connected || createOpening || stemOpening || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open) return;
  sidechainBinding = { epoch: sessionEpoch, document: draftDocumentIdentity(session) };
  element<HTMLInputElement>('stinger-sidechain-name').value = `sidechain-${Date.now()}`;
  element<HTMLInputElement>('stinger-sidechain-gain').value = '0';
  element<HTMLInputElement>('stinger-sidechain-enabled').checked = true;
  element<HTMLInputElement>('stinger-sidechain-ack').checked = false;
  element('stinger-sidechain-error').hidden = true;
  sidechainDialog.showModal(); render();
}
function submitSidechain(): void {
  if (!sidechainDialog.open || !sidechainBinding || !session || isBusy() || !connected) return;
  const owner = sidechainBinding, current = session, name = element<HTMLInputElement>('stinger-sidechain-name').value;
  const gain = element<HTMLInputElement>('stinger-sidechain-gain').value;
  const problem = !ownsCheckpoint(owner) ? '当前草稿已变化，请取消后重新核对。' : sidechainAttachProblem() || nameError(name)
    || (!/^-?(?:0|[1-9][0-9]*)$/.test(gain) || Number(gain) < -60 || Number(gain) > 0 ? 'Music 增益必须为 -60 至 0 的整数。' : null)
    || (!element<HTMLInputElement>('stinger-sidechain-ack').checked ? '请确认新名称与历史重置边界。' : null);
  if (problem) { element('stinger-sidechain-error').textContent = problem; element('stinger-sidechain-error').hidden = false; return; }
  const sidechainEnabled = element<HTMLInputElement>('stinger-sidechain-enabled').checked;
  dismissSidechain();
  void startOperation('stinger-sidechain-attach', `/api/sessions/${encodeURIComponent(current.id)}/stinger-sidechain-attach`, {
    name, expectedRevision: current.revision, expectedDraftSha256: current.draft.draft_sha256, expectedPlanSha256: current.draft.plan_sha256,
    musicGainDb: Number(gain), sidechainEnabled, acknowledged: true,
  }, () => ownsCheckpoint(owner) && !sidechainAttachProblem());
}
const attachDialog = element<HTMLDialogElement>('stinger-attach-dialog');
let attachBinding: { epoch: number; document: string } | null = null;
let attachSelectionEpoch = 0;
let attachPreparing = false;
const attachPayloads = new WeakMap<Pending, Blob>();
function attachProblem(): string | null {
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  if (bootstrap?.capabilities.constantTempoStingerAttachV1 !== true) return '本机未启用首次添加 Stinger 的独立工具。';
  const draft = session?.draft;
  if (!draft || draft.schema !== 'bugu.sme.web-draft/v3' || !sameConstantTempo(draft.constant_tempo, draft.constant_tempo) || draft.stinger_overlay || draft.fixed_sidechain || draft.cue_timing || draft.constant_tempo_stinger_edit) return '仅支持尚无 Stinger 的普通恒定 BPM V3 项目。';
  if (session?.saved !== true || draft.dirty !== false || draft.source_dirty !== false || draft.history_dirty !== false) return '请先另存当前修改，再向已保存的干净项目添加 Stinger。';
  if (![draft.draft_sha256, draft.plan_sha256].every(hash => typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash))) return '草稿身份不完整，请重新打开项目核对。';
  return null;
}
function invalidateAttachSelection(): void {
  attachSelectionEpoch++;
  element<HTMLInputElement>('stinger-attach-rights').checked = false;
  element<HTMLInputElement>('stinger-attach-ack').checked = false;
  element('stinger-attach-file-status').textContent = '选择与声明已重置；提交时重新核对当前 WAV 的大小和 SHA-256。';
}
function dismissAttach(): void { invalidateAttachSelection(); attachBinding = null; element<HTMLInputElement>('stinger-attach-file').value = ''; attachDialog.close(); render(); }
function showAttach(): void {
  if (attachProblem() || isBusy() || !connected || createOpening || stemOpening || replaceDialog.open || attachDialog.open || mediaDialog.open || sidechainDialog.open || checkpointDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open) return;
  attachBinding = { epoch: sessionEpoch, document: draftDocumentIdentity(session) };
  element<HTMLInputElement>('stinger-attach-name').value = `stinger-${new Date().toISOString().replace(/[-:]/g, '').slice(0, 15).replace('T', '-')}`;
  element<HTMLInputElement>('stinger-attach-id').value = crypto.randomUUID().replace(/-/g, '').slice(0, 16);
  element<HTMLSelectElement>('stinger-attach-sync').value = 'next_bar';
  element<HTMLInputElement>('stinger-attach-file').value = '';
  element('stinger-attach-error').hidden = true;
  element('stinger-attach-file-status').textContent = '仅上传已兼容 WAV；不会自动转换、裁剪、补齐、归一化或播放。';
  invalidateAttachSelection(); attachDialog.showModal(); render();
}
function canonicalStingerWav(data: ArrayBuffer): boolean {
  if (data.byteLength < 46 || data.byteLength > 96044 || (data.byteLength - 44) % 2 !== 0) return false;
  const bytes = new Uint8Array(data), view = new DataView(data);
  const tag = (offset: number, value: string): boolean => [...value].every((c, i) => bytes[offset + i] === c.charCodeAt(0));
  return tag(0, 'RIFF') && tag(8, 'WAVE') && tag(12, 'fmt ') && tag(36, 'data') && view.getUint32(4, true) === data.byteLength - 8 && view.getUint32(16, true) === 16 && view.getUint16(20, true) === 1 && view.getUint16(22, true) === 1 && view.getUint32(24, true) === 48000 && view.getUint32(28, true) === 96000 && view.getUint16(32, true) === 2 && view.getUint16(34, true) === 16 && view.getUint32(40, true) === data.byteLength - 44;
}
async function attachDigest(data: ArrayBuffer): Promise<string> { return [...new Uint8Array(await crypto.subtle.digest('SHA-256', data))].map(value => value.toString(16).padStart(2, '0')).join(''); }
async function submitAttach(): Promise<void> {
  if (!attachDialog.open || replaceDialog.open || !attachBinding || isBusy() || !connected || !session) return;
  const owner = attachBinding, selection = attachSelectionEpoch, current = session;
  const file = element<HTMLInputElement>('stinger-attach-file').files?.[0];
  const name = element<HTMLInputElement>('stinger-attach-name').value, stingerId = element<HTMLInputElement>('stinger-attach-id').value;
  const sync = element<HTMLSelectElement>('stinger-attach-sync').value;
  const owned = (): boolean => attachDialog.open && attachBinding === owner && ownsCheckpoint(owner) && selection === attachSelectionEpoch && element<HTMLInputElement>('stinger-attach-file').files?.[0] === file;
  const fail = (message: string): void => { element('stinger-attach-error').textContent = message; element('stinger-attach-error').hidden = false; };
  const problem = !ownsCheckpoint(owner) ? '当前项目或草稿已变化，请取消后重新核对。' : attachProblem() || nameError(name);
  if (problem) { fail(problem); return; }
  if (!/^[a-f0-9]{16}$/.test(stingerId) || /^0+$/.test(stingerId) || !['immediate', 'next_beat', 'next_bar'].includes(sync)) { fail('Stinger ID 必须为非零的 16 位小写十六进制，触发方式须为所列选项。'); return; }
  if (!file || !/\.wav$/i.test(file.name) || file.size < 46 || file.size > 96044) { fail('请选择 46–96044 bytes 的兼容 WAV（1–48000 帧）。'); return; }
  if (!element<HTMLInputElement>('stinger-attach-rights').checked || !element<HTMLInputElement>('stinger-attach-ack').checked) { fail('请分别确认素材使用权，以及上传和新副本历史边界。'); return; }
  attachPreparing = true; render();
  try {
    const data = await file.arrayBuffer(); if (!owned()) return;
    if (data.byteLength !== file.size || !canonicalStingerWav(data)) throw new Error('仅支持标准 44-byte WAV 头、48 kHz 单声道 PCM16、1–48000 帧；不接受额外块或其他格式。');
    const inputSha256 = await attachDigest(data); if (!owned()) return;
    element('stinger-attach-file-status').textContent = `${file.name} · ${file.size} bytes · SHA-256 ${inputSha256}`;
    if (recoveryUnavailable || !recovery?.instanceId) await refreshRecovery();
    if (!owned()) return;
    if (recoveryUnavailable || !recovery?.instanceId) throw new Error('无法确认服务身份，未上传文件。');
    const id = requestId();
    const manifest = { schema: 'bugu.sme.constant-tempo-stinger-attach-upload/v1', requestId: id, instanceId: recovery.instanceId, name, expectedRevision: current.revision, expectedDraftSha256: current.draft.draft_sha256, expectedPlanSha256: current.draft.plan_sha256, stingerId, sync, acknowledged: true, filename: file.name, license: 'user-declared', inputBytes: data.byteLength, inputSha256 };
    if (new TextEncoder().encode(file.name).length > 255 || encodeURIComponent(JSON.stringify(manifest)).length > 4096) throw new Error('文件名或请求过长，请使用更短的文件名。');
    pending = { kind: 'stinger-attach', serverInstanceId: recovery.instanceId, requestId: id, path: `/api/sessions/${encodeURIComponent(current.id)}/stinger-attach`, body: { manifest }, operationId: null, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false };
    attachPayloads.set(pending, new Blob([data])); checkpointOwners.set(pending, owner);
    clearPortableExport(); clearRuntimeExport(); draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); savePending();
    dismissAttach(); await submitPending();
  } catch (error) { if (owned()) fail(errorText(error)); }
  finally { attachPreparing = false; render(); }
}
async function restoreAttachUpload(): Promise<void> {
  const operation = pending;
  if (!operation || operation.kind !== 'stinger-attach' || operation.operationId || attachPreparing || polling || submitting) return;
  const file = element<HTMLInputElement>('stinger-attach-retry-file').files?.[0];
  const manifest = operation.body.manifest as { filename: string; inputBytes: number; inputSha256: string } | undefined;
  if (!file || !manifest || file.name !== manifest.filename || file.size !== manifest.inputBytes || file.size < 46 || file.size > 96044) { setNotice('请选择原请求的同名、同大小 WAV。原请求仍保留。', 'warning'); return; }
  attachPreparing = true; render();
  try {
    const data = await file.arrayBuffer();
    if (!canonicalStingerWav(data) || data.byteLength !== manifest.inputBytes || await attachDigest(data) !== manifest.inputSha256) throw new Error('所选 WAV 与原请求不一致，未重新发送。');
    if (pending !== operation || element<HTMLInputElement>('stinger-attach-retry-file').files?.[0] !== file) return;
    attachPayloads.set(operation, new Blob([data])); await submitPending();
  } catch (error) { if (pending === operation) setNotice(errorText(error), 'warning'); }
  finally { attachPreparing = false; render(); }
}
async function submitAttachUpload(operation: Pending): Promise<{ operationId: string }> {
  const response = await fetch(operation.path, { method: 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: { 'Content-Type': 'application/octet-stream', 'X-Bugu-Token': token, 'X-Bugu-Stinger-Attach': encodeURIComponent(JSON.stringify(operation.body.manifest)) }, body: attachPayloads.get(operation) });
  let value: { operationId?: string; error?: { code?: string; message?: string } };
  try { value = await response.json(); } catch { throw new ApiError(502, 'invalid_response', '添加 Stinger 响应不可读，原请求已保留。'); }
  if (!response.ok) throw new ApiError(response.status, value.error?.code || 'request_failed', value.error?.message || '添加 Stinger 被拒绝。');
  if (typeof value.operationId !== 'string' || !value.operationId) throw new ApiError(502, 'invalid_response', '添加 Stinger 缺少操作标识，原请求已保留。');
  connected = true; return { operationId: value.operationId };
}
const replaceDialog = element<HTMLDialogElement>('stinger-media-replace-dialog');
let replaceBinding: { epoch: number; document: string } | null = null;
let replaceSelectionEpoch = 0;
let replacePreparing = false;
const replacePayloads = new WeakMap<Pending, Blob>();
function replaceProblem(): string | null {
  if (bootstrap?.capabilities.constantTempoStingerMediaReplaceV1 !== true) return '本机未启用独立 Stinger 音效替换工具。';
  const draft = session?.draft;
  if (!draft || draft.schema !== 'bugu.sme.web-draft/v3' || !sameConstantTempo(draft.constant_tempo, draft.constant_tempo) || draft.constant_tempo_stinger_edit?.schema !== 'bugu.sme.constant-tempo-stinger-edit/v1' || !draft.stinger_overlay || draft.fixed_sidechain || draft.cue_timing || fixedMeterSession()) return '仅支持已保存的恒定 BPM Stinger 项目，不支持 Cue、侧链或固定 6/8。';
  if (session?.saved !== true || draft.dirty !== false || draft.source_dirty !== false || draft.history_dirty !== false || session.actionCount !== 0) return '请先保存并重新打开干净项目；替换不允许待应用操作。';
  if (routeAudition.selection()?.mode === 'custom') return '请先清除自选临时路线，再替换 Stinger 音效。';
  if (![draft.draft_sha256, draft.plan_sha256].every(hash => typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash))) return '草稿身份不完整，请重新打开项目核对。';
  try { if (!/^[a-f0-9]{64}$/.test(JSON.parse(draft.stinger_overlay.definition).audio_sha256)) return '现有 Stinger 音效身份不完整。'; } catch { return '现有 Stinger 定义不可读。'; }
  return null;
}
function invalidateReplaceSelection(): void {
  replaceSelectionEpoch++;
  element<HTMLInputElement>('stinger-media-replace-rights').checked = false;
  element<HTMLInputElement>('stinger-media-replace-ack').checked = false;
  element('stinger-media-replace-file-status').textContent = '选择与声明已重置；提交时重新核对当前 WAV 的大小和 SHA-256。';
}
function dismissReplace(): void { invalidateReplaceSelection(); replaceBinding = null; element<HTMLInputElement>('stinger-media-replace-file').value = ''; replaceDialog.close(); render(); }
function showReplace(): void {
  if (replaceProblem() || isBusy() || !connected || createOpening || stemOpening || attachDialog.open || replaceDialog.open || mediaDialog.open || sidechainDialog.open || checkpointDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open) return;
  replaceBinding = { epoch: sessionEpoch, document: draftDocumentIdentity(session) };
  element<HTMLInputElement>('stinger-media-replace-name').value = `stinger-${new Date().toISOString().replace(/[-:]/g, '').slice(0, 15).replace('T', '-')}`;
  element<HTMLInputElement>('stinger-media-replace-file').value = '';
  element('stinger-media-replace-error').hidden = true;
  element('stinger-media-replace-file-status').textContent = '仅上传已兼容 WAV；不会自动转换、裁剪、补齐、归一化或播放。';
  invalidateReplaceSelection(); replaceDialog.showModal(); render();
}
async function submitReplace(): Promise<void> {
  if (!replaceDialog.open || !replaceBinding || isBusy() || !connected || !session) return;
  const owner = replaceBinding, selection = replaceSelectionEpoch, current = session;
  const file = element<HTMLInputElement>('stinger-media-replace-file').files?.[0];
  const name = element<HTMLInputElement>('stinger-media-replace-name').value;
  const owned = (): boolean => replaceDialog.open && replaceBinding === owner && ownsCheckpoint(owner) && selection === replaceSelectionEpoch && element<HTMLInputElement>('stinger-media-replace-file').files?.[0] === file;
  const fail = (message: string): void => { element('stinger-media-replace-error').textContent = message; element('stinger-media-replace-error').hidden = false; };
  const problem = !ownsCheckpoint(owner) ? '当前项目或草稿已变化，请取消后重新核对。' : replaceProblem() || nameError(name);
  if (problem) { fail(problem); return; }
  if (!file || !/\.wav$/i.test(file.name) || file.size < 46 || file.size > 96044) { fail('请选择 46–96044 bytes 的兼容 WAV（1–48000 帧）。'); return; }
  if (!element<HTMLInputElement>('stinger-media-replace-rights').checked || !element<HTMLInputElement>('stinger-media-replace-ack').checked) { fail('请分别确认素材使用权，以及上传和新副本历史边界。'); return; }
  replacePreparing = true; render();
  try {
    const data = await file.arrayBuffer(); if (!owned()) return;
    if (data.byteLength !== file.size || !canonicalStingerWav(data)) throw new Error('仅支持标准 44-byte WAV 头、48 kHz 单声道 PCM16、1–48000 帧；不接受额外块或其他格式。');
    const inputSha256 = await attachDigest(data); if (!owned()) return;
    element('stinger-media-replace-file-status').textContent = `${file.name} · ${file.size} bytes · SHA-256 ${inputSha256}`;
    if (recoveryUnavailable || !recovery?.instanceId) await refreshRecovery();
    if (!owned()) return;
    if (recoveryUnavailable || !recovery?.instanceId) throw new Error('无法确认服务身份，未上传文件。');
    const definition = current.draft.schema === 'bugu.sme.web-draft/v3' ? current.draft.stinger_overlay!.definition : '';
    const expectedOverlaySha256 = await attachDigest(new TextEncoder().encode(definition).buffer); if (!owned()) return;
    const expectedAudioSha256 = JSON.parse(definition).audio_sha256;
    const id = requestId();
    const manifest = { schema: 'bugu.sme.constant-tempo-stinger-media-replace-upload/v1', requestId: id, instanceId: recovery.instanceId, name, expectedRevision: current.revision, expectedDraftSha256: current.draft.draft_sha256, expectedPlanSha256: current.draft.plan_sha256, expectedOverlaySha256, expectedAudioSha256, acknowledged: true, filename: file.name, license: 'user-declared', inputBytes: data.byteLength, inputSha256 };
    if (new TextEncoder().encode(file.name).length > 255 || encodeURIComponent(JSON.stringify(manifest)).length > 4096) throw new Error('文件名或请求过长，请使用更短的文件名。');
    pending = { kind: 'stinger-media-replace', serverInstanceId: recovery.instanceId, requestId: id, path: `/api/sessions/${encodeURIComponent(current.id)}/stinger-media-replace`, body: { manifest }, operationId: null, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false };
    replacePayloads.set(pending, new Blob([data])); checkpointOwners.set(pending, owner);
    clearPortableExport(); clearRuntimeExport(); draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); savePending();
    dismissReplace(); await submitPending();
  } catch (error) { if (owned()) fail(errorText(error)); }
  finally { replacePreparing = false; render(); }
}
async function restoreReplaceUpload(): Promise<void> {
  const operation = pending;
  if (!operation || operation.kind !== 'stinger-media-replace' || operation.operationId || replacePreparing || polling || submitting) return;
  const file = element<HTMLInputElement>('stinger-media-replace-retry-file').files?.[0];
  const manifest = operation.body.manifest as { filename: string; inputBytes: number; inputSha256: string } | undefined;
  if (!file || !manifest || file.name !== manifest.filename || file.size !== manifest.inputBytes || file.size < 46 || file.size > 96044) { setNotice('请选择原请求的同名、同大小 WAV。原请求仍保留。', 'warning'); return; }
  replacePreparing = true; render();
  try {
    const data = await file.arrayBuffer();
    if (!canonicalStingerWav(data) || data.byteLength !== manifest.inputBytes || await attachDigest(data) !== manifest.inputSha256) throw new Error('所选 WAV 与原请求不一致，未重新发送。');
    if (pending !== operation || element<HTMLInputElement>('stinger-media-replace-retry-file').files?.[0] !== file) return;
    replacePayloads.set(operation, new Blob([data])); await submitPending();
  } catch (error) { if (pending === operation) setNotice(errorText(error), 'warning'); }
  finally { replacePreparing = false; render(); }
}
async function submitReplaceUpload(operation: Pending): Promise<{ operationId: string }> {
  const response = await fetch(operation.path, { method: 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: { 'Content-Type': 'application/octet-stream', 'X-Bugu-Token': token, 'X-Bugu-Stinger-Media-Replace': encodeURIComponent(JSON.stringify(operation.body.manifest)) }, body: replacePayloads.get(operation) });
  let value: { operationId?: string; error?: { code?: string; message?: string } };
  try { value = await response.json(); } catch { throw new ApiError(502, 'invalid_response', '替换 Stinger 音效 响应不可读，原请求已保留。'); }
  if (!response.ok) throw new ApiError(response.status, value.error?.code || 'request_failed', value.error?.message || '替换 Stinger 音效 被拒绝。');
  if (typeof value.operationId !== 'string' || !value.operationId) throw new ApiError(502, 'invalid_response', '替换 Stinger 音效 缺少操作标识，原请求已保留。');
  connected = true; return { operationId: value.operationId };
}

let checkpointBinding: { epoch: number; document: string } | null = null;
const checkpointOwners = new WeakMap<Pending, { epoch: number; document: string }>();
function checkpointKind(): 'checkpoint' | 'stinger-checkpoint' {
  const d = session?.draft;
  return d?.schema === 'bugu.sme.web-draft/v3' && Boolean(d.stinger_overlay || d.constant_tempo_stinger_edit) ? 'stinger-checkpoint' : 'checkpoint';
}
function checkpointProblem(): string | null {
  if (checkpointKind() === 'checkpoint') return genericCheckpointProblem();
  const d = session?.draft;
  if (bootstrap?.capabilities.constantTempoStingerCheckpointV1 !== true) return '本机未启用独立 Stinger 继续编辑副本工具；普通副本能力不能代替。';
  if (!d || d.schema !== 'bugu.sme.web-draft/v3' || !sameConstantTempo(d.constant_tempo, d.constant_tempo) || d.constant_tempo_stinger_edit?.schema !== 'bugu.sme.constant-tempo-stinger-edit/v1' || !d.stinger_overlay || d.cue_timing || d.fixed_sidechain || fixedMeterSession()) return '仅支持明确启用的恒定 BPM Stinger 当前草稿，不支持 Cue、侧链或固定 6/8。';
  if (routeAudition.selection()?.mode === 'custom') return '请清除自选临时路线；继续编辑副本固化当前完整草稿，不固化临时试听路线。';
  if (![d.draft_sha256, d.plan_sha256].every(h => typeof h === 'string' && /^[a-f0-9]{64}$/.test(h))) return '草稿身份不完整，请重新核对。';
  return null;
}
function genericCheckpointProblem(): string | null {
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  if (session?.draft.schema === 'bugu.sme.web-draft/v3' && (session.draft.constant_tempo !== undefined || session.draft.constant_tempo_checkpoint !== undefined)) {
    const draft = session.draft, marker = draft.constant_tempo_checkpoint;
    if (!sameConstantTempo(draft.constant_tempo, draft.constant_tempo) || !marker || typeof marker !== 'object' || Array.isArray(marker) || Object.keys(marker).length !== 1 || marker.schema !== 'bugu.sme.constant-tempo-checkpoint/v1') return '此工具未提供恒定速度继续编辑副本能力。';
  }
  if (bootstrap?.capabilities.graphCheckpointV3 !== true) return '本机未启用创建继续编辑副本能力。';
  const draft = session?.draft;
  if (!draft || draft.schema !== 'bugu.sme.web-draft/v3' || draft.stinger_overlay || draft.fixed_sidechain) return '仅支持普通、出口 Cue 与明确启用副本能力的恒定速度 V3；不支持 V1/V2、Stinger 或固定侧链。';
  if (![draft.draft_sha256, draft.plan_sha256].every(hash => typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash))) return '草稿身份不完整，不能创建副本，请重新核对工作副本。';
  return null;
}
function ownsCheckpoint(owner: { epoch: number; document: string }): boolean {
  return owner.epoch === sessionEpoch && owner.document === draftDocumentIdentity(session);
}
function dismissCheckpoint(): void { checkpointBinding = null; checkpointDialog.close(); render(); }
function showCheckpoint(): void {
  if (checkpointProblem() || isBusy() || !connected || createOpening || stemOpening || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open) return;
  checkpointBinding = { epoch: sessionEpoch, document: draftDocumentIdentity(session) };
  const stinger = checkpointKind() === 'stinger-checkpoint';
  element('checkpoint-title').textContent = stinger ? '创建 Stinger 继续编辑副本' : '创建继续编辑副本';
  element('stinger-checkpoint-description').hidden = !stinger;
  element('checkpoint-description').hidden = stinger;
  element<HTMLInputElement>('checkpoint-name').value = `copy-${new Date().toISOString().replace(/[-:]/g, '').slice(0, 15).replace('T', '-')}`;
  element<HTMLInputElement>('checkpoint-ack').checked = false;
  element('checkpoint-error').hidden = true;
  checkpointDialog.showModal(); render();
}
function submitCheckpoint(): void {
  if (!checkpointDialog.open || sidechainDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || !checkpointBinding || isBusy() || !connected || !session) return;
  const owner = checkpointBinding, name = element<HTMLInputElement>('checkpoint-name').value;
  const problem = !ownsCheckpoint(owner) ? '当前草稿已变化，请取消并重新打开窗口核对。' : checkpointProblem() || nameError(name) || (!element<HTMLInputElement>('checkpoint-ack').checked ? '请明确确认新名称与历史边界后再创建。' : null);
  if (problem) { element('checkpoint-error').textContent = problem; element('checkpoint-error').hidden = false; return; }
  const current = session, kind = checkpointKind();
  dismissCheckpoint();
  void startOperation(kind, `/api/sessions/${encodeURIComponent(current.id)}/${kind}`, {
    name, expectedRevision: current.revision, expectedDraftSha256: current.draft.draft_sha256,
    expectedPlanSha256: current.draft.plan_sha256, acknowledged: true,
  }, () => ownsCheckpoint(owner) && checkpointKind() === kind && !checkpointProblem());
}
// Media update binds the selected bytes and declaration to the current document.
const mediaDialog = element<HTMLDialogElement>('media-update-dialog');
let mediaBinding: { epoch: number; document: string } | null = null;
let mediaSelectionEpoch = 0;
let mediaPreparing = false;
let mediaPreparedFile: File | null = null;
const mediaPayloads = new WeakMap<Pending, Blob>();
function mediaProblem(): string | null {
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  if (session?.draft.schema === 'bugu.sme.web-draft/v3' && (session.draft.constant_tempo !== undefined || session.draft.constant_tempo_media_update !== undefined)) {
    const draft = session.draft, marker = draft.constant_tempo_media_update;
    if (!sameConstantTempo(draft.constant_tempo, draft.constant_tempo) || draft.cue_timing || !marker || typeof marker !== 'object' || Array.isArray(marker) || Object.keys(marker).length !== 1 || marker.schema !== 'bugu.sme.constant-tempo-media-update/v1') return '此工具未提供恒定速度音源更新能力。';
  }
  if (bootstrap?.capabilities.mediaUpdateV3 !== true) return '本机未启用音源更新能力。';
  const draft = session?.draft;
  if (!draft || draft.schema !== 'bugu.sme.web-draft/v3' || draft.stinger_overlay || draft.fixed_sidechain) return '仅支持普通、出口 Cue 与明确启用音源更新能力的恒定速度 V3。';
  if (![draft.draft_sha256, draft.plan_sha256].every(hash => /^[a-f0-9]{64}$/.test(hash))) return '当前草稿身份不完整。';
  return null;
}
function invalidateMediaSelection(): void {
  mediaSelectionEpoch++;
  element<HTMLInputElement>('media-update-ack').checked = false;
  element('media-update-file-status').textContent = mediaPreparedFile ? 'prepared.wav · 已核验的非无损衍生文件，仅保存在本页内存。原始文件与转换证据须单独保留；项目只绑定衍生 WAV。请重新填写声明并确认新副本历史边界。' : '文件将在提交前核对大小与 SHA-256；兼容格式以原生验证为准。';
}
function dismissMedia(): void { mediaPreparedFile = null; invalidateMediaSelection(); mediaBinding = null; mediaDialog.close(); render(); }
function mediaTargetDetails(): void {
  const id = element<HTMLSelectElement>('media-update-sound').value;
  const draft = session?.draft;
  element('media-update-target').textContent = draft?.schema === 'bugu.sme.web-draft/v3' ? draft.states.flatMap(state => state.layers.filter(layer => layer.sound_id === id).map(layer => `状态 ${state.name} [${state.id}] · 轨道 ${layer.name} [${layer.id}] · 路径 ${layer.path}`)).join('；') : '';
}
function showMedia(): void {
  if (mediaProblem() || isBusy() || !connected || createOpening || stemOpening || replaceDialog.open || attachDialog.open || mediaDialog.open || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open) return;
  mediaBinding = { epoch: sessionEpoch, document: draftDocumentIdentity(session) };
  const select = element<HTMLSelectElement>('media-update-sound'); select.replaceChildren(new Option('请选择当前已分配的 sound ID', ''));
  const draft = session!.draft as DraftV3, seen = new Set<string>();
  for (const state of draft.states) for (const layer of state.layers) if (!seen.has(layer.sound_id)) { seen.add(layer.sound_id); select.append(new Option(`${layer.sound_id} · ${layer.sound_name}`, layer.sound_id)); }
  element<HTMLInputElement>('media-update-name').value = `media-${new Date().toISOString().replace(/[-:]/g, '').slice(0, 15).replace('T', '-')}`;
  mediaPreparedFile = null;
  element<HTMLInputElement>('media-update-file').required = true;
  element<HTMLInputElement>('media-update-file').value = '';
  element<HTMLInputElement>('media-update-license').value = '';
  element('media-update-error').hidden = true;
  invalidateMediaSelection(); mediaTargetDetails(); mediaDialog.showModal(); render();
}
async function submitMedia(): Promise<void> {
  if (!mediaDialog.open || !mediaBinding || isBusy() || !connected || !session) return;
  const owner = mediaBinding, selection = mediaSelectionEpoch;
  const name = element<HTMLInputElement>('media-update-name').value;
  const soundId = element<HTMLSelectElement>('media-update-sound').value;
  const license = element<HTMLInputElement>('media-update-license').value.trim();
  const file = mediaPreparedFile ?? element<HTMLInputElement>('media-update-file').files?.[0];
  const current = session;
  const owned = (): boolean => mediaDialog.open && mediaBinding === owner && ownsCheckpoint(owner) && selection === mediaSelectionEpoch;
  const fail = (message: string): void => { element('media-update-error').textContent = message; element('media-update-error').hidden = false; };
  const problem = !ownsCheckpoint(owner) ? '当前草稿已变化，请重新打开窗口。' : mediaProblem() || nameError(name);
  if (problem) { fail(problem); return; }
  if (current.draft.schema !== 'bugu.sme.web-draft/v3' || !current.draft.states.some(state => state.layers.some(layer => layer.sound_id === soundId))) { fail('请选择当前已分配的 sound ID；未分配声音请先添加到轨道。'); return; }
  if (!file || !/\.wav$/i.test(file.name) || file.size <= 0 || file.size > 1024 * 1024) { fail('请选择不超过 1 MiB 的非空兼容 WAV；其他录音请先使用 WAV 准备工作台。'); return; }
  if (new TextEncoder().encode(license).length > 1024 || /\p{Cc}/u.test(license)) { fail('来源与授权声明最多 1024 UTF-8 bytes，请使用单行文字，不含控制字符。'); return; }
  if (!license || !element<HTMLInputElement>('media-update-ack').checked) { fail('请填写来源与授权声明，并明确同意文件上传和新副本历史边界。'); return; }
  mediaPreparing = true; render();
  try {
    const data = await file.arrayBuffer(); if (!owned()) return;
    if (data.byteLength !== file.size) throw new Error('读取的文件大小已变化，请重选。');
    const digest = async (bytes: ArrayBuffer): Promise<string> => [...new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))].map(value => value.toString(16).padStart(2, '0')).join('');
    const sha256 = await digest(data); if (!owned()) return;
    element('media-update-file-status').textContent = `${file.name} · ${file.size} bytes · SHA-256 ${sha256}。格式待原生验证。`;
    if (recoveryUnavailable || !recovery?.instanceId) await refreshRecovery();
    if (!owned()) return;
    if (recoveryUnavailable || !recovery?.instanceId) throw new Error('无法确认服务身份，未上传文件。');
    const id = requestId();
    const manifest = { schema: 'bugu.sme.media-update-upload/v1', requestId: id, name, expectedRevision: current.revision, expectedDraftSha256: current.draft.draft_sha256, expectedPlanSha256: current.draft.plan_sha256, acknowledged: true, soundId, filename: file.name, bytes: file.size, sha256, license };
    const json = new TextEncoder().encode(JSON.stringify(manifest));
    if (json.byteLength > 8192) throw new Error('文件名或来源授权声明过长，完整声明不得超过 8192 UTF-8 bytes。');
    const bytes = new Uint8Array(12 + json.length + data.byteLength); bytes.set(new TextEncoder().encode('BUGUMED1')); new DataView(bytes.buffer).setUint32(8, json.length, true); bytes.set(json, 12); bytes.set(new Uint8Array(data), 12 + json.length);
    const archiveSha256 = await digest(bytes.buffer); if (!owned()) return;
    pending = { kind: 'media-update', serverInstanceId: recovery.instanceId, requestId: id, path: `/api/sessions/${encodeURIComponent(current.id)}/update-media`, body: { manifest, name, archiveSha256, archiveBytes: bytes.length, instanceId: recovery.instanceId }, operationId: null, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false };
    mediaPayloads.set(pending, new Blob([bytes])); checkpointOwners.set(pending, owner);
    clearPortableExport(); clearRuntimeExport(); draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); savePending();
    dismissMedia(); await submitPending();
  } catch (error) { if (owned()) fail(errorText(error)); }
  finally { mediaPreparing = false; render(); }
}
async function restoreMediaUpload(): Promise<void> {
  const operation = pending;
  if (!operation || operation.kind !== 'media-update' || operation.operationId || mediaPreparing || polling || submitting) return;
  const file = element<HTMLInputElement>('media-update-retry-file').files?.[0];
  const manifest = operation.body.manifest as { filename: string; bytes: number; sha256: string } | undefined;
  if (!file || !manifest || file.size !== manifest.bytes || file.name !== manifest.filename || file.size > 1024 * 1024) { setNotice('请选择原请求的同名、同大小 WAV。原请求仍保留。', 'warning'); return; }
  mediaPreparing = true; render();
  try {
    const data = await file.arrayBuffer();
    const digest = async (bytes: ArrayBuffer): Promise<string> => [...new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))].map(value => value.toString(16).padStart(2, '0')).join('');
    if (data.byteLength !== manifest.bytes || await digest(data) !== manifest.sha256) throw new Error('所选文件摘要与原请求不一致。原请求仍保留。');
    const json = new TextEncoder().encode(JSON.stringify(manifest));
    if (json.length > 8192) throw new Error('原请求声明超出大小限制。');
    const bytes = new Uint8Array(12 + json.length + data.byteLength); bytes.set(new TextEncoder().encode('BUGUMED1')); new DataView(bytes.buffer).setUint32(8, json.length, true); bytes.set(json, 12); bytes.set(new Uint8Array(data), 12 + json.length);
    if (bytes.length !== operation.body.archiveBytes || await digest(bytes.buffer) !== operation.body.archiveSha256) throw new Error('原请求绑定不一致，未重发。');
    if (pending !== operation || element<HTMLInputElement>('media-update-retry-file').files?.[0] !== file) return;
    mediaPayloads.set(operation, new Blob([bytes]));
    await submitPending();
  } catch (error) { if (pending === operation) setNotice(errorText(error), 'warning'); }
  finally { mediaPreparing = false; render(); }
}
async function submitMediaUpload(operation: Pending): Promise<{ operationId: string }> {
  const response = await fetch(operation.path, { method: 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: {
    'Content-Type': 'application/octet-stream', 'X-Bugu-Token': token, 'X-Bugu-Request-Id': operation.requestId,
    'X-Bugu-Media-Manifest': encodeURIComponent(JSON.stringify(operation.body.manifest)), 'X-Bugu-Import-Name': encodeURIComponent(String(operation.body.name)),
    'X-Bugu-Archive-Bytes': String(operation.body.archiveBytes), 'X-Bugu-Archive-Sha256': String(operation.body.archiveSha256), 'X-Bugu-Instance-Id': String(operation.body.instanceId),
  }, body: mediaPayloads.get(operation) });
  let value: { operationId?: string; error?: { code?: string; message?: string } };
  try { value = await response.json(); } catch { throw new ApiError(502, 'invalid_response', '音源更新响应不可读，原请求已保留。'); }
  if (!response.ok) throw new ApiError(response.status, value.error?.code || 'request_failed', value.error?.message || '音源更新被拒绝。');
  if (typeof value.operationId !== 'string' || !value.operationId) throw new ApiError(502, 'invalid_response', '音源更新缺少操作标识，原请求已保留。');
  connected = true; return { operationId: value.operationId };
}
const livePlay = element<HTMLButtonElement>('live-play');
const liveStop = element<HTMLButtonElement>('live-stop');
const liveRecheck = element<HTMLButtonElement>('live-recheck');
let lastLiveIdentity: LiveIdentity | null = null;
const live = new LivePlayer(message => { element('live-status').textContent = message; }, identity => {
  const previous = lastLiveIdentity; lastLiveIdentity = identity;
  store(STORAGE.live, identity ? JSON.stringify(identity) : null); render();
  if (!identity && previous) void refreshAfterLiveClosure(previous);
});
let graphLive: GraphEdgeLivePlayer | null = null;
let lastGraphLiveIdentity: GraphEdgeLiveIdentity | null = null;
let graphEdgeOptionsBinding='';
function anyLiveActive():boolean{return live.active||Boolean(graphLive?.active);}
function stopAllLive():void{live.stop();graphLive?.stop();}
async function recheckCurrentLive():Promise<void>{const instance=recoveryUnavailable?null:recovery?.instanceId||null;if(graphLive?.active)await graphLive.recheck(instance);else await live.recheck(instance);}
function ensureGraphLive():GraphEdgeLivePlayer {
 if(!graphLive)graphLive=new GraphEdgeLivePlayer(message=>{element('graph-live-status').textContent=message;},identity=>{
  const previous=lastGraphLiveIdentity;lastGraphLiveIdentity=identity;store(STORAGE.graphLive,identity?JSON.stringify(identity):null);render();
  if(!identity&&previous)void refreshAfterLiveClosure(previous);
 });
 return graphLive;
}
function graphLiveEdges():{id:string;from:string;to:string}[]{
 const d=session?.draft;if(!d||d.schema!=='bugu.sme.web-draft/v3'||d.constant_tempo||d.fixed_meter||d.cue_timing||d.stinger_overlay||d.fixed_sidechain||d.states.length<2||d.states.length>8||d.edges.length<1||d.edges.length>8)return [];
 const layers=d.states.flatMap(s=>s.layers);
 if(d.states.some(s=>s.layers.length<1||s.layers.length>4)||layers.length>16||new Set(layers.map(l=>l.sound_id)).size!==layers.length||layers.some(l=>!Number.isInteger(l.gain_db)||l.gain_db< -60||l.gain_db>0))return [];
 return d.edges.filter(e=>e.from===d.initial_state&&e.to!==e.from);
}
function renderGraphLive(busy:boolean):void {
 const section=element('graph-live-controls'),select=element<HTMLSelectElement>('graph-live-edge'),edges=graphLiveEdges();
 section.hidden=session?.draft.schema!=='bugu.sme.web-draft/v3'&&!graphLive?.active;
 const binding=JSON.stringify({session:session?.id,revision:session?.revision,artifact:session?.artifact?.id,edges});
 if(binding!==graphEdgeOptionsBinding){graphEdgeOptionsBinding=binding;select.replaceChildren(...edges.map(e=>new Option(`${e.from} → ${e.to} (${e.id})`,e.id)));}
 select.disabled=busy||!edges.length;
 element<HTMLButtonElement>('graph-live-play').disabled=busy||!connected||recoveryUnavailable||!recovery?.instanceId||bootstrap?.capabilities.graphEdgeLiveV1!==true||!session?.artifact||isDraftAudio(session.artifact)||(session.artifact.routeAudition?.schema!=='bugu.sme.route-audition/v1'||session.artifact.routeAudition.mode!=='default')||session.draft.dirty||!edges.some(e=>e.id===select.value);
 element<HTMLButtonElement>('graph-live-transition').disabled=!graphLive?.canTransition;
 element<HTMLButtonElement>('graph-live-stop').disabled=!graphLive?.canStop;
 element<HTMLButtonElement>('graph-live-recheck').hidden=!graphLive?.active;
 element<HTMLButtonElement>('graph-live-recheck').disabled=!graphLive?.canRecheck;
 element('graph-live-availability').textContent='仅普通 V3 固定 120 BPM / 4/4：先保存并 Build，选择初始状态的一条出边；每次 Play 只能手动切换一次。全图已用音源不可重复，轨增益限整数 -60..0 dB。不是完整图 Live；不支持 Cue、其他速度、6/8、Stinger、sidechain。executed 表示已执行，settled 才表示观测到淡化结束；停止并确认清理后才可新播放。输出到当前浏览器，非设备资格。';
}
let wavPreparation: ReturnType<typeof mountWavPreparation> | null = null;
let recovery: RecoverySnapshot | null = null;
let recoveryUnavailable = false;
let bootstrap: Bootstrap | null = null;
let session: SessionSnapshot | null = null;
let sessionEpoch = 0;
let createOpening = false;
let createBinding: number | null = null;
let selected: string[] = [];
let gainBinding = '';
let clearGraphSoundSwap: (() => void) | null = null;
let graphCanvas: GraphCanvasHandle | null = null;
let sourceWaveform: SourceWaveformHandle | null = null;
let mediaCatalog: MediaCatalogHandle | null = null;
let canvasSessionId: string | null = null;
let canvasStateId: string | null = null;
let canvasEdgeId: string | null = null;
const gainForm = element<HTMLFormElement>('gain-form');
const gainInput = element<HTMLInputElement>('layer-gain');
const gainApply = element<HTMLButtonElement>('apply-gain');
const trackPanel = element('variable-tracks');
const removeTrack = element<HTMLButtonElement>('remove-track');
const addTrackForm = element<HTMLFormElement>('add-track-form');
const addTrackScene = element<HTMLSelectElement>('add-track-scene');
const addTrackSound = element<HTMLSelectElement>('add-track-sound');
const addTrackId = element<HTMLInputElement>('add-track-id');
const addTrack = element<HTMLButtonElement>('add-track');
let trackBinding = '';
let pending: Pending | null = null;
let connected = false;
let polling = false;
let submitting: Pending | null = null;
let loading = false;
let cancelSending = false;
let logs: LogEntry[] = [];
let renderedArtifact: Artifact | null = null;
let audioUrl: string | null = null;
let audioRequest: AbortController | null = null;
let audioLoading = false;
let audioError: string | null = null;
let playedArtifactId: string | null = null;
let operationDiagnosticIds = new Set<string>();
const routeAudition = new RouteAudition(element('route-audition'), () => { invalidateRuntimeTimeline(); invalidateAudio(true); render(); });
const buildRouteBindings = new WeakMap<Pending, string>();
let draftAuditionEpoch = 0;
type DraftAuditionOwner = { epoch: number; attempt: number; route: string; document: string };
const draftAuditionOwners = new WeakMap<Pending, DraftAuditionOwner>();
// Only an explicitly started, current, persisted audition may authorize playback.
// This is deliberately not stored or reconstructed from a restored session.
let draftAudioBinding: (DraftAuditionOwner & { artifact: string }) | null = null;
function draftDocumentIdentity(value: SessionSnapshot | null): string {
  return value ? JSON.stringify([value.id, value.projectId, value.revision, value.actionCount, value.generation, value.saved, value.draft]) : '';
}
function draftAuditionOwner(): DraftAuditionOwner {
  return { epoch: sessionEpoch, attempt: draftAuditionEpoch, route: routeAudition.fingerprint(), document: draftDocumentIdentity(session) };
}
function ownsDraftAudition(owner: DraftAuditionOwner | undefined | null): boolean {
  return Boolean(owner && owner.epoch === sessionEpoch && owner.attempt === draftAuditionEpoch && owner.route === routeAudition.fingerprint() && owner.document === draftDocumentIdentity(session));
}
// Constant-tempo Stinger is a separate, narrowly versioned authoring profile.
// Neither a BPM nor the ordinary tempo edit marker grants overlay support.
function isConstantTempoStinger(draft: DraftV3): boolean {
  const marker = draft.constant_tempo_stinger_edit;
  return Boolean(draft.constant_tempo && marker && typeof marker === 'object' && !Array.isArray(marker)
    && sameConstantTempo(draft.constant_tempo, draft.constant_tempo)
    && Object.keys(marker).length === 1 && marker.schema === 'bugu.sme.constant-tempo-stinger-edit/v1'
    && draft.stinger_overlay && !draft.cue_timing && !draft.fixed_sidechain);
}
function usesConstantTempoStinger(draft: DraftV3): boolean {
  return draft.constant_tempo_stinger_arrangement !== undefined || draft.constant_tempo_stinger_edit !== undefined || Boolean(draft.constant_tempo && draft.stinger_overlay);
}
function canEditStinger(draft: DraftV3): boolean {
  if(isAuthoredTiming(draft))return false;
  if (draft.constant_tempo !== undefined || draft.constant_tempo_stinger_edit !== undefined)
    return isConstantTempoStinger(draft) && bootstrap?.capabilities.constantTempoStingerEditV1 === true;
  return Boolean(draft.stinger_overlay && !draft.cue_timing && bootstrap?.capabilities.stingerOverlayEditV1 === true);
}
function canBuildStinger(draft: DraftV3): boolean {
  if (draft.constant_tempo !== undefined || draft.constant_tempo_stinger_edit !== undefined)
    return isConstantTempoStinger(draft) && bootstrap?.capabilities.constantTempoStingerBuildV1 === true;
  return Boolean(draft.stinger_overlay && bootstrap?.capabilities.stingerOverlayBuildV1 === true);
}
function canArrangeStinger(draft: DraftV3): boolean {
  const marker = draft.constant_tempo_stinger_arrangement;
  return Boolean(canEditStinger(draft) && isConstantTempoStinger(draft)
    && marker && typeof marker === 'object' && !Array.isArray(marker)
    && Object.keys(marker).length === 1 && marker.schema === 'bugu.sme.constant-tempo-stinger-arrangement/v1');
}
// A native marker opts into arrangement, never merely the tempo label.
function usesFixedMeter(draft: DraftV3 | undefined): boolean {return Boolean(draft && (draft.fixed_meter!==undefined || draft.fixed_meter_edit!==undefined));}
function validFixedMeterDraft(draft:DraftV3):boolean {
  const marker=draft.fixed_meter_edit;
  return usesFixedMeter(draft)&&isFixedMeter(draft.fixed_meter)&&Boolean(marker&&typeof marker==='object'&&!Array.isArray(marker)&&Object.keys(marker).length===1&&marker.schema==='bugu.sme.fixed-meter-edit/v1')
    &&!Object.keys(draft).some(k=>k.startsWith('constant_tempo'))&&draft.cue_timing===undefined&&draft.stinger_overlay===undefined&&draft.fixed_sidechain===undefined;
}
function fixedMeterSession():boolean {return session?.draft.schema==='bugu.sme.web-draft/v3'&&usesFixedMeter(session.draft);}
function canArrangeGraph(draft: DraftV3): boolean {
  if(isAuthoredTiming(draft))return false;
  if (usesConstantSidechain(draft)) return false;
  if(usesFixedMeter(draft))return validFixedMeterDraft(draft)&&bootstrap?.capabilities.fixedMeterEditV1===true;
  if (usesConstantTempoStinger(draft)) return canArrangeStinger(draft);
  const marker = draft.constant_tempo_edit;
  if (draft.constant_tempo === undefined && marker === undefined) return true;
  return Boolean(draft.constant_tempo && sameConstantTempo(draft.constant_tempo, draft.constant_tempo)
    && marker && typeof marker === 'object' && !Array.isArray(marker)
    && Object.keys(marker).length === 1 && marker.schema === 'bugu.sme.constant-tempo-edit/v1'
    && !draft.cue_timing && !draft.stinger_overlay && !draft.fixed_sidechain);
}
function isDraftAudio(artifact: Artifact | null | undefined): boolean {
  return Boolean(artifact?.draftAudition || artifact?.constantTempoStingerDraft);
}
function constantSidechainArtifactMatches(artifact: Artifact): boolean {
  const d = session?.draft, m = artifact.constantTempoStingerSidechain, o = artifact.overlay, side = artifact.sidechain;
  if (!d || d.schema !== 'bugu.sme.web-draft/v3' || !isConstantSidechain(d) || bootstrap?.capabilities.constantTempoStingerSidechainBuildV1 !== true
    || !session?.saved || d.dirty || !m || Object.keys(m).length !== 5 || m.schema !== 'bugu.sme.constant-tempo-stinger-sidechain-artifact/v1' || m.bpm !== d.constant_tempo!.bpm
    || !o || !side || artifact.constantTempoStinger || artifact.constantTempoStingerDraft || artifact.routeAudition || artifact.draftAudition
    || JSON.stringify(session.artifact) !== JSON.stringify(artifact)) return false;
  try {
    const overlay = JSON.parse(d.stinger_overlay!.definition), config = JSON.parse(d.fixed_sidechain!.definition);
    return [m.overlaySha256,m.audioSha256,m.sidechainDefinitionSha256,side.dspContractSha256].every(h => /^[a-f0-9]{64}$/.test(h))
      && m.audioSha256 === overlay.audio_sha256 && o.eventId === overlay.stinger_id && o.sync === overlay.sync && o.acknowledged === true
      && side.dspContractSha256 === '9e21b89d47b7c3b7b3f5fbd52e88cf77cb694a6eed9cf9f2507597ecb40bc5c9'
      && side.musicGainDb === config.music_gain_db && side.sidechainEnabled === config.sidechain_enabled && side.resourcesReleased === true
      && ['scheduled','render_shutdown'].includes(side.retirementKind) && o.requestedFrame === stingerTriggerFrame
      && [o.requestedFrame,o.effectiveFrame,o.boundaryFrame,o.drainedFrame,side.installedFrame,side.retiredFrame].every(n => Number.isSafeInteger(n) && n >= 0)
      && o.requestedFrame > 0 && o.requestedFrame % 256 === 0 && o.effectiveFrame >= o.requestedFrame && o.boundaryFrame >= o.effectiveFrame && o.drainedFrame >= o.boundaryFrame
      && side.retiredFrame >= side.installedFrame;
  } catch { return false; }
}
function constantTempoStingerArtifactMatches(artifact: Artifact): boolean {
  const draft = session?.draft, marker = artifact.constantTempoStinger, overlay = artifact.overlay;
  if (!draft || draft.schema !== 'bugu.sme.web-draft/v3' || !isConstantTempoStinger(draft)
    || !marker || marker.schema !== 'bugu.sme.constant-tempo-stinger-artifact/v1' || marker.bpm !== draft.constant_tempo!.bpm
    || !overlay || artifact.sidechain || artifact.routeAudition || artifact.draftAudition
    || JSON.stringify(session!.artifact) !== JSON.stringify(artifact)) return false;
  let definition: {stinger_id: string; sync: string};
  try { definition = JSON.parse(draft.stinger_overlay!.definition); } catch { return false; }
  if (overlay.eventId !== definition.stinger_id || overlay.sync !== definition.sync || overlay.acknowledged !== true
    || overlay.requestedFrame !== stingerTriggerFrame
    || ![overlay.requestedFrame, overlay.effectiveFrame, overlay.boundaryFrame, overlay.drainedFrame].every(value => Number.isSafeInteger(value) && value >= 0)
    || overlay.requestedFrame <= 0 || overlay.requestedFrame % 256 !== 0 || overlay.effectiveFrame < overlay.requestedFrame
    || overlay.drainedFrame < overlay.boundaryFrame) return false;
  const proof = artifact.constantTempoStingerDraft;
  if (!proof) return canBuildStinger(draft) && session!.saved && !draft.dirty;
  return bootstrap?.capabilities.constantTempoStingerDraftAuditionV1 === true
    && ownsDraftAudition(draftAudioBinding) && draftAudioBinding!.artifact === JSON.stringify(artifact)
    && proof.schema === 'bugu.sme.constant-tempo-stinger-draft-audition/v1'
    && proof.baseProjectSha256 === draft.base_project_sha256 && proof.authoritySha256 === draft.authority_sha256
    && proof.savedRevision === draft.saved_revision && proof.documentRevision === draft.document_revision
    && proof.generation === draft.generation && proof.generation === session!.generation
    && proof.renderedGeneration === proof.generation + 1
    && proof.draftPlanSha256 === draft.plan_sha256 && proof.actionCount === session!.actionCount
    && proof.dirty === draft.dirty && proof.sourceDirty === draft.source_dirty && proof.historyDirty === draft.history_dirty
    && [proof.baseProjectSha256, proof.authoritySha256, proof.draftPlanSha256].every(hash => typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash))
    && [proof.savedRevision, proof.documentRevision, proof.generation, proof.actionCount, proof.renderedGeneration].every(value => Number.isSafeInteger(value) && value >= 0)
    && [proof.dirty, proof.sourceDirty, proof.historyDirty].every(value => typeof value === 'boolean');
}
function draftAuditionProblem(): string | null {
  if(session?.draft.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(session.draft))return '作者时间表须先另存并重新打开，然后构建实际输出 WAV；未开放脏草稿试听。';
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  const combo = session?.draft;
  if (combo?.schema === 'bugu.sme.web-draft/v3' && usesConstantTempoStinger(combo)) {
    if (!isConstantTempoStinger(combo) || bootstrap?.capabilities.constantTempoStingerDraftAuditionV1 !== true) return '本机未启用恒定速度 Stinger 草稿试听。';
    if (![combo.draft_sha256, combo.plan_sha256].every(hash => typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash))) return '草稿身份不完整，请重新核对当前工作副本。';
    if (!Number.isSafeInteger(stingerTriggerFrame) || stingerTriggerFrame <= 0 || stingerTriggerFrame >= 1048576 || stingerTriggerFrame % 256 !== 0) return '触发帧必须为小于 1048576 的正整数且 256 对齐。';
    return null;
  }
  if (session?.draft.schema === 'bugu.sme.web-draft/v3' && !canArrangeGraph(session.draft)) return '此工具未提供恒定速度编曲与草稿试听能力；请先另存，再构建试听。';
  if (bootstrap?.capabilities.draftAuditionV3 !== true) return '本机未启用当前草稿离线试听。';
  const draft = session?.draft;
  if (!draft || draft.schema !== 'bugu.sme.web-draft/v3' || draft.stinger_overlay || draft.fixed_sidechain) return '仅支持普通与出口 Cue V3 草稿；不支持 V1/V2、Stinger、固定侧链或 Live。';
  if (![draft.draft_sha256, draft.plan_sha256].every(hash => /^[a-f0-9]{64}$/.test(hash))) return '草稿身份不完整，请重新核对当前工作副本。';
  if (!routeAudition.canBuild()) return '请明确选择有效的本次试听路线。';
  return null;
}
function draftArtifactMatches(artifact: Artifact): boolean {
  const a=artifact.authoredTiming,d=session?.draft;
  if(a||d?.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(d))return Boolean(a&&d?.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(d)&&session?.saved&&!d.dirty&&session.actionCount===0&&!artifact.draftAudition&&!artifact.routeAudition&&!artifact.constantTempoStinger&&!artifact.constantTempoStingerSidechain&&a.schema==='bugu.sme.authored-scene-artifact/v1'&&a.projectSha256===d.draft_sha256&&a.policySha256===d.policy_sha256&&a.sourceProvenanceSha256===d.provenance_sha256&&a.loopFrames===d.authored_timing?.loop_frames&&a.regionCount===d.authored_timing?.regions.length&&[a.bankSha256,a.timingSha256,a.sourceProvenanceSha256].every(h=>/^[a-f0-9]{64}$/.test(h))&&Boolean(a.overlaySha256)===Boolean(d.stinger_overlay)&&Boolean(a.sidechainSha256)===Boolean(d.fixed_sidechain));

  if (artifact.constantTempoStingerSidechain || session?.draft.schema === 'bugu.sme.web-draft/v3' && usesConstantSidechain(session.draft)) return constantSidechainArtifactMatches(artifact);
  if (artifact.constantTempoStinger || artifact.constantTempoStingerDraft
    || (session?.draft.schema === 'bugu.sme.web-draft/v3' && usesConstantTempoStinger(session.draft))) return constantTempoStingerArtifactMatches(artifact);
  const draft = session?.draft, proof = artifact.draftAudition;
  if (!proof) return !session?.artifact?.draftAudition;
  if (!draft || draft.schema !== 'bugu.sme.web-draft/v3' || draft.stinger_overlay || draft.fixed_sidechain
    || !canArrangeGraph(draft) || artifact.overlay || artifact.sidechain || !artifact.routeAudition || bootstrap?.capabilities.draftAuditionV3 !== true || !ownsDraftAudition(draftAudioBinding)
    || draftAudioBinding!.artifact !== JSON.stringify(artifact) || JSON.stringify(session!.artifact) !== JSON.stringify(artifact)
    || proof.schema !== 'bugu.sme.draft-audition/v1') return false;
  return proof.baseProjectSha256 === draft.base_project_sha256 && proof.authoritySha256 === draft.authority_sha256
    && proof.savedRevision === draft.saved_revision && proof.documentRevision === draft.document_revision
    && proof.generation === draft.generation && proof.generation === session!.generation
    && proof.draftPlanSha256 === draft.plan_sha256 && proof.actionCount === session!.actionCount
    && proof.dirty === draft.dirty && proof.sourceDirty === draft.source_dirty && proof.historyDirty === draft.history_dirty
    && [proof.baseProjectSha256, proof.authoritySha256, proof.draftPlanSha256].every(hash => typeof hash === 'string' && /^[a-f0-9]{64}$/.test(hash))
    && [proof.savedRevision, proof.documentRevision, proof.generation, proof.actionCount].every(value => Number.isSafeInteger(value) && value >= 0)
    && [proof.dirty, proof.sourceDirty, proof.historyDirty].every(value => typeof value === 'boolean');
}
let runtimeExportEpoch = 0;
const runtimeExportBindings = new WeakMap<Pending, string>();
let runtimeExportRequest: AbortController | null = null;
let runtimeExportUrl: string | null = null;
let runtimeExportFilename = '';
let runtimeExportSha256 = '';
let runtimeExportReadyBinding = '';
let runtimeExportLoading = false;
const exportBindings = new WeakMap<Pending, string>();
let exportRequest: AbortController | null = null;
let exportUrl: string | null = null;
let exportFilename = '';
let exportReadyBinding = '';
let exportLoading = false;
// ZIP bytes remain in memory only, never in browser recovery storage.
const importFiles = new WeakMap<Pending, File>();
const importOwners = new WeakMap<Pending, number>();
let importPreparing = false;
let importSelectionEpoch = 0;
type StemUploadProfile = 'graph-v3' | 'graph-cue-v3' | 'graph-constant-tempo-v3' | 'graph-fixed-meter-v3';
const STEM_TEMPO_LOOPS: Record<string, number> = { '120': 384000, '125': 368640, '128': 360000, '144': 320000, '150': 307200 };
function stemMeterSelection():boolean{return element<HTMLSelectElement>('stem-profile').value==='graph-fixed-meter-v3';}
function stemTempoSelection(): boolean { return element<HTMLSelectElement>('stem-profile').value === 'graph-constant-tempo-v3'; }
function preparedStemCompatible(target?: PreparationTarget): boolean {
  if (!target || stemMeterSelection()) return false;
  if (target.profile === 'mono48k-eight-second/v1') return target.frames === 384000 && target.bpm === undefined && (!stemTempoSelection() || element<HTMLSelectElement>('stem-bpm').value === '120');
  return target.profile === 'mono48k-four-bar-constant-tempo/v1' && typeof target.bpm === 'number' && Number.isInteger(target.bpm) && Object.hasOwn(STEM_TEMPO_LOOPS, String(target.bpm)) && stemTempoSelection() && String(target.bpm) === element<HTMLSelectElement>('stem-bpm').value && target.frames === STEM_TEMPO_LOOPS[String(target.bpm)];
}
function validStemManifestProfile(manifest: StemUploadManifest): boolean {
  if(!manifest||typeof manifest!=='object'||Array.isArray(manifest))return false;
  if(manifest?.profile==='graph-fixed-meter-v3')return manifest.schema==='bugu.sme.stem-upload/fixed-meter-v1'&&manifest.bpm===120&&manifest.bpm_unit==='quarter'&&manifest.meter_numerator===6&&manifest.meter_denominator===8&&Array.isArray(manifest.beat_groups)&&manifest.beat_groups.length===2&&manifest.beat_groups.every(n=>n===3);
  if(['bpm_unit','meter_numerator','meter_denominator','beat_groups'].some(k=>Object.hasOwn(manifest,k)))return false;
  return manifest?.profile === 'graph-constant-tempo-v3'
    ? manifest.schema === 'bugu.sme.stem-upload/constant-tempo-v1' && Number.isInteger(manifest.bpm) && Object.hasOwn(STEM_TEMPO_LOOPS, String(manifest.bpm))
    : manifest?.schema === 'bugu.sme.stem-upload/v1' && (manifest.profile === 'graph-v3' || manifest.profile === 'graph-cue-v3') && manifest.bpm === undefined;
}
type StemUploadManifest = {
  schema: 'bugu.sme.stem-upload/v1' | 'bugu.sme.stem-upload/constant-tempo-v1' | 'bugu.sme.stem-upload/fixed-meter-v1';
  bpm_unit?:'quarter';meter_numerator?:6;meter_denominator?:8;beat_groups?:[3,3];
  bpm?: number;
  profile: StemUploadProfile;
  scenes: { name: string; stems: { name: string; filename: string; bytes: number; sha256: string; license: string }[] }[];
};
const STEM_UPLOAD_LIMIT = 16 * 1024 * 1024;
const stemDialog = element<HTMLDialogElement>('stem-create-dialog');
const stemPayloads = new WeakMap<Pending, Uint8Array<ArrayBuffer>>();
const stemOwners = new WeakMap<Pending, number>();
// Import-time originals and assignments stay in memory, never in Pending/storage.
// Identity is a numbered selection entry, not a filename or content hash.
type StemTraySource = {
  id: string; file: File; license: string; derived?: boolean; preparationTarget?: PreparationTarget;
  // Refreshed retries use the original per-slot declarations, not an inferred
  // source declaration. These file-only links remain fixed after completion.
  recoveryOnly: boolean;
  row: HTMLElement; declaration: HTMLInputElement; usage: HTMLElement; remove: HTMLButtonElement; earlier: HTMLButtonElement; later: HTMLButtonElement;
};
let stemTray: StemTraySource[] = [];
let stemTraySequence = 0;
type StemBatchEntry = { slotId: string; sourceId: string; previousLicense: string };
let stemBatchReview: { binding: StemSelectionBinding; mode: string; entries: StemBatchEntry[] } | null = null;
let stemBatchUndo: { binding: StemSelectionBinding; entries: StemBatchEntry[] } | null = null;
const stemAssignments = new Map<string, string>();
let stemOpening = false;
let stemPreparing = false;
let stemBinding: number | null = null;
let stemSelectionEpoch = 0;
let stemModalEpoch = 0;
let stemProgrammaticCloses = 0;
type StemCheck = NonNullable<OperationSnapshot['stemCheck']>;
type StemSelectionBinding = {
  session: number;
  modal: number;
  selection: number;
  metadata: string;
  files: (File | undefined)[];
};
const stemSelections = new WeakMap<Pending, StemSelectionBinding>();
let stemCheckFeedback: {
  binding: StemSelectionBinding;
  result?: StemCheck;
  message: string;
  passed: boolean;
} | null = null;

function isStemCheck(operation: Pending | null): boolean {
  return operation?.kind === 'check-stems' && operation.path === '/api/projects/check-stems';
}
function isStemUpload(operation: Pending | null): boolean {
  return isStemCreation(operation) || isStemCheck(operation);
}
function stemCapability(kind: 'create' | 'check-stems'): boolean {
  if(stemMeterSelection())return kind==='create'?bootstrap?.capabilities.fixedMeterCreateV1===true:bootstrap?.capabilities.fixedMeterPreflightV1===true;
  return kind === 'check-stems' ? bootstrap?.capabilities.stemProjectPreflightV1 === true : bootstrap?.capabilities.stemProjectCreateV3 === true;
}
function captureStemSelection(): StemSelectionBinding {
  return { session: sessionEpoch, modal: stemModalEpoch, selection: stemSelectionEpoch,
    metadata: stemMetadata(), files: stemSlots().map(slot => slot.file) };
}
function ownsStemSelection(binding: StemSelectionBinding | undefined): binding is StemSelectionBinding {
  return Boolean(binding && binding.session === sessionEpoch && binding.modal === stemModalEpoch &&
    binding.selection === stemSelectionEpoch && binding.metadata === stemMetadata() &&
    stemSlots().every((slot, index) => slot.file === binding.files[index]));
}
function clearStemCheckFeedback(): void {
  if (stemCheckFeedback && ui.noticeText.textContent === stemCheckFeedback.message) ui.notice.hidden = true;
  stemCheckFeedback = null;
}
function renderStemCheck(): void {
  if (stemCheckFeedback && !ownsStemSelection(stemCheckFeedback.binding)) clearStemCheckFeedback();
  const feedback = stemCheckFeedback;
  const panel = element('stem-check-result');
  panel.hidden = !feedback;
  panel.textContent = feedback?.message || '';
  panel.classList.toggle('stem-check-passed', Boolean(feedback?.passed));
  panel.classList.toggle('stem-check-failed', Boolean(feedback && !feedback.passed));
  const issueSlot = stemIssueSlot(feedback?.result);
  for (const slot of stemSlots()) {
    const failed = issueSlot?.scene === slot.scene - 1 && issueSlot?.stem === slot.stem - 1;
    const input = stemInput(`${slot.id}-file`);
    const selector = element<HTMLSelectElement>(`${slot.id}-source`);
    if (failed) selector.setAttribute('aria-invalid', 'true'); else selector.removeAttribute('aria-invalid');
    if (failed) { input.setAttribute('aria-invalid', 'true'); input.setAttribute('aria-describedby', `${slot.id}-file-status stem-check-result`); }
    else { input.removeAttribute('aria-invalid'); input.setAttribute('aria-describedby', `${slot.id}-file-status`); }
  }
}

function isStemCreation(operation: Pending | null): boolean {
  return operation?.kind === 'create' && operation.path === '/api/projects/from-stems';
}
function stemRetry(): Pending | null {
  return isStemUpload(pending) && !pending!.operationId ? pending : null;
}
function stemError(message: string): void {
  element('stem-create-error').textContent = message;
  element('stem-create-error').hidden = false;
}
function stemInput(id: string): HTMLInputElement { return element<HTMLInputElement>(id); }
function stemSlots(): { scene: number; stem: number; id: string; file: File | undefined; source: StemTraySource | undefined }[] {
  return Array.from({ length: 16 }, (_, index) => {
    const scene = Math.floor(index / 4) + 1, stem = index % 4 + 1;
    const id = `stem-${scene}-${stem}`;
    const source = stemTray.find(entry => entry.id === stemAssignments.get(id));
    return { scene, stem, id, source, file: source?.file ?? stemInput(`${id}-file`).files?.[0] };
  });
}
function stemMetadata(): string {
  return JSON.stringify([
    stemInput('stem-project-name').value, element<HTMLSelectElement>('stem-profile').value,
    stemMeterSelection()?['bugu.sme.stem-upload/fixed-meter-v1',120,'quarter',6,8,[3,3]]:stemTempoSelection() ? ['bugu.sme.stem-upload/constant-tempo-v1', element<HTMLSelectElement>('stem-bpm').value] : ['bugu.sme.stem-upload/v1'],
    ...Array.from({ length: 4 }, (_, index) => stemInput(`stem-scene-${index + 1}`).value),
    ...stemSlots().map(slot => [stemInput(`${slot.id}-name`).value, stemInput(`${slot.id}-license`).value, slot.source?.id]),
    stemTray.map(source => [source.id, source.file.name, source.file.size, source.license, source.recoveryOnly]),
  ]);
}
function stemControlsBlocked(): boolean {
  return draftDownloadBusy() || Boolean(wavPreparation?.busy()) || stemPreparing || importPreparing || loading || polling || Boolean(submitting) || anyLiveActive() ||
    Boolean(session?.locked) || Boolean(pending && !stemRetry()) || (![bootstrap?.capabilities.stemProjectCreateV3,bootstrap?.capabilities.stemProjectPreflightV1,bootstrap?.capabilities.fixedMeterCreateV1,bootstrap?.capabilities.fixedMeterPreflightV1].some(value=>value===true));
}
function stemSelectionChanged(): void {
  stemSelectionEpoch++;
  element('stem-batch-status').textContent = '';
  // A newly chosen tray/mapping must not silently replay the old cached body.
  // Its metadata remains authoritative until explicit exact reselection succeeds.
  if (stemRetry()) stemPayloads.delete(stemRetry()!);
  renderStemCreation();
}
function stemTrayEditable(): boolean {
  return stemDialog.open && stemBinding === sessionEpoch && !stemControlsBlocked();
}
function clearStemAssignment(id: string): void {
  if (stemAssignments.delete(id) && !stemRetry()) stemInput(`${id}-license`).value = '';
  stemInput(`${id}-file`).value = '';
}
function removeStemTraySources(ids: Set<string>): void {
  for (const [slot, source] of stemAssignments) if (ids.has(source)) clearStemAssignment(slot);
  stemTray = stemTray.filter(source => !ids.has(source.id));
  element('stem-tray-list').replaceChildren(...stemTray.map(source => source.row));
}
function addStemTrayFiles(files: File[], derived = false, preparationTarget?: PreparationTarget): void {
  if (derived && !preparedStemCompatible(preparationTarget)) throw new Error('预处理目标与新建项目类型或 BPM 不符。请明确选择匹配项目，不会自动改速。');
  if (!stemTrayEditable() || !files.length) return;
  if (files.length + stemTray.length > 16) { stemError('暂存区最多 16 份原始 WAV。此次未添加任何文件；请先移除不需要的条目。'); return; }
  if (files.some(file => !/\.wav$/i.test(file.name) || /[\\/]/.test(file.name) || !validStemText(file.name, 255) || !Number.isSafeInteger(file.size) || file.size <= 0)) {
    stemError('暂存区只接受有效命名的非空 WAV 文件。此次未添加任何文件；不会转换其他格式。'); return;
  }
  for (const file of files) {
    const id = String(++stemTraySequence), row = node('section', 'stem-tray-source');
    const heading = node('h4', '', `${derived ? '衍生文件（非无损）' : '原始文件'} #${id} · ${file.name} · ${file.size} 字节`);
    const label = node('label', '', `#${id} 来源与授权声明（分配槽只读关联）`);
    const declaration = node('input'); declaration.type = 'text'; declaration.maxLength = 1024; declaration.autocomplete = 'off';
    declaration.id = `stem-tray-${id}-license`; label.htmlFor = declaration.id;
    const usage = node('p', 'field-hint'); usage.id = `stem-tray-${id}-usage`; usage.setAttribute('aria-live', 'polite');
    const remove = node('button', 'button ghost small', `移除 #${id} 并清空其分配槽`); remove.type = 'button'; remove.id = `stem-tray-${id}-remove`;
    remove.setAttribute('aria-describedby', usage.id);
    const earlier = node('button', 'button ghost small', `上移 #${id}`), later = node('button', 'button ghost small', `下移 #${id}`);
    earlier.type = later.type = 'button'; earlier.id = `stem-tray-${id}-earlier`; later.id = `stem-tray-${id}-later`;
    const source: StemTraySource = { id, file, license: '', derived, preparationTarget, recoveryOnly: Boolean(stemRetry()), row, declaration, usage, remove, earlier, later };
    for (const [button, offset] of [[earlier, -1], [later, 1]] as const) button.addEventListener('click', () => {
      if (!stemTrayEditable() || pending || source.recoveryOnly) return;
      const index = stemTray.indexOf(source), next = index + offset;
      if (index < 0 || next < 0 || next >= stemTray.length) return;
      [stemTray[index], stemTray[next]] = [stemTray[next], stemTray[index]];
      element('stem-tray-list').replaceChildren(...stemTray.map(entry => entry.row));
      stemSelectionChanged(); button.focus();
    });
    if (source.recoveryOnly) { label.textContent = `#${id} 恢复时只关联文件；授权见各分配槽`; declaration.placeholder = '沿用原请求逐槽声明，修改授权请移除后重新添加'; }
    declaration.addEventListener('input', () => {
      if (!stemTrayEditable() || stemRetry() || source.recoveryOnly) { declaration.value = source.license; return; }
      source.license = declaration.value; stemSelectionChanged();
    });
    remove.addEventListener('click', () => {
      if (!stemTrayEditable()) return;
      removeStemTraySources(new Set([id])); stemSelectionChanged();
    });
    row.append(heading, label, declaration, usage, earlier, later, remove); stemTray.push(source);
  }
  element('stem-tray-list').replaceChildren(...stemTray.map(source => source.row));
  element('stem-create-error').hidden = true;
  stemSelectionChanged();
}
function renderStemTray(disabled: boolean, retry: Pending | null): void {
  stemInput('stem-tray-files').disabled = disabled || stemTray.length >= 16;
  element<HTMLButtonElement>('clear-stem-tray').disabled = disabled || !stemTray.length;
  const slots = stemSlots();
  const warnings: string[] = [];
  for (const source of stemTray) {
    source.declaration.disabled = disabled || Boolean(retry) || source.recoveryOnly;
    source.declaration.value = source.license;
    source.remove.disabled = disabled;
    source.earlier.disabled = disabled || Boolean(pending) || source.recoveryOnly || stemTray.indexOf(source) === 0;
    source.later.disabled = disabled || Boolean(pending) || source.recoveryOnly || stemTray.indexOf(source) === stemTray.length - 1;
    const assigned = slots.filter(slot => slot.source === source);
    source.usage.textContent = `${assigned.length} 次分配：${assigned.map(slot => `场景 ${slot.scene} / 槽 ${slot.stem}`).join('、') || '未分配'}。${retry || source.recoveryOnly ? '恢复选择只关联文件，逐槽授权沿用原请求；修改授权请移除后重新添加。' : '修改上方声明会同步到这些槽。'}`;
    for (let scene = 1; scene <= 4; scene++) {
      const simultaneous = assigned.filter(slot => slot.scene === scene);
      if (simultaneous.length > 1) warnings.push(`原始文件 #${source.id} 在场景 ${scene} 的槽 ${simultaneous.map(slot => slot.stem).join('、')} 同时复用`);
    }
  }
  for (const slot of slots) {
    const selector = element<HTMLSelectElement>(`${slot.id}-source`);
    // Do not replace options during every declaration keystroke (keep focus).
    const values = ['', ...stemTray.map(source => source.id)];
    if (Array.from(selector.options).map(option => option.value).join(',') !== values.join(',')) {
      selector.replaceChildren(new Option('手动选择本机 WAV', ''), ...stemTray.map(source => new Option(`#${source.id} · ${source.file.name}`, source.id)));
    }
    for (const option of Array.from(selector.options)) {
      const source = stemTray.find(entry => entry.id === option.value);
      option.disabled = Boolean(source?.recoveryOnly && !retry && source !== slot.source);
    }
    selector.value = slot.source?.id || ''; selector.disabled = disabled;
    const declaration = stemInput(`${slot.id}-license`);
    declaration.readOnly = Boolean(slot.source);
    if (slot.source && !retry && !slot.source.recoveryOnly) declaration.value = slot.source.license;
    element(`${slot.id}-license-link`).textContent = retry || slot.source?.recoveryOnly ? '恢复原请求：授权声明已固定；选择只关联 WAV 文件。' : slot.source ? `只读关联原始文件 #${slot.source.id} 的声明，请在暂存区修改。` : '手动文件：请逐槽核对来源与授权声明。';
  }
  element('stem-tray-status').textContent = `${stemTray.length} / 16 份暂存原始文件条目 · ${stemTray.reduce((bytes, source) => bytes + source.file.size, 0)} 字节（未按名称或内容合并）。${retry ? '原请求恢复：不会自动分配或发送；请按原映射明确选择，最终核对完整请求一致。' : '添加文件不会自动填槽；每槽须明确选择。'}`;
  const warning = element('stem-tray-warning'); warning.hidden = !warnings.length;
  warning.textContent = warnings.length ? `${warnings.join('；')}。同时播放可能叠加音量或削波；不会自动衰减、改增益或补造音频。` : '';
}
// This is local file organization only. Native checks and publication remain
// explicit subsequent requests with their existing exact body/recovery contract.
function stemBatchAllowed(): boolean {
  return stemTrayEditable() && connected && !recoveryUnavailable && Boolean(recovery?.instanceId) && !recovery?.warnings.length && !recovery?.active && recovery?.diskRecovery?.status !== 'blocked' && !pending && !stemTray.some(source => source.recoveryOnly);
}
function clearStemBatchReview(): void {
  stemBatchReview = null;
  stemInput('stem-batch-ack').checked = false;
  element('stem-batch-preview-list').replaceChildren();
  element('stem-batch-summary').textContent = '';
}
function stemBatchMode(): string { return element<HTMLSelectElement>('stem-batch-mode').value; }
function renderStemBatch(): void {
  if (!stemDialog.open || stemBinding !== sessionEpoch) element('stem-batch-status').textContent = '';
  if (stemBatchReview && (!ownsStemSelection(stemBatchReview.binding) || stemBatchReview.mode !== stemBatchMode() || !stemDialog.open)) clearStemBatchReview();
  if (stemBatchUndo && (!ownsStemSelection(stemBatchUndo.binding) || !stemDialog.open)) { stemBatchUndo = null; element('stem-batch-status').textContent = ''; }
  const allowed = stemBatchAllowed();
  element<HTMLSelectElement>('stem-batch-mode').disabled = !allowed;
  element<HTMLButtonElement>('preview-stem-batch').disabled = !allowed || !stemTray.length;
  const visible = Boolean(stemBatchReview);
  if (!visible) stemInput('stem-batch-ack').checked = false;
  element('stem-batch-review').hidden = !visible;
  stemInput('stem-batch-ack').disabled = !allowed || !visible;
  element<HTMLButtonElement>('apply-stem-batch').disabled = !allowed || !visible || !stemInput('stem-batch-ack').checked;
  element<HTMLButtonElement>('cancel-stem-batch').disabled = !visible;
  element<HTMLButtonElement>('undo-stem-batch').disabled = !allowed || !stemBatchUndo;
}
function previewStemBatch(): void {
  if (!stemBatchAllowed()) return;
  clearStemBatchReview();
  const mode = stemBatchMode(), slots = stemSlots(), empty = slots.filter(slot => !slot.file && !slot.source);
  const reject = (message: string): void => { stemError(message); renderStemBatch(); };
  if (mode !== 'ordered-empty' && mode !== 'repeat-four') return reject('请明确选择批量映射方式；不会按文件名猜测。');
  if (!empty.length) return reject('没有空槽。批量分配不会覆盖已有文件或来源。');
  if ((mode === 'ordered-empty' && stemTray.length !== empty.length) || (mode === 'repeat-four' && stemTray.length !== 4)) {
    return reject(mode === 'ordered-empty' ? `按顺序分配需要暂存条目数与空槽数相等（当前 ${stemTray.length} 份 / ${empty.length} 空槽）。` : '四音源复用方式需要恰好 4 份暂存条目，按顺序对应每场景的音源 1–4。');
  }
  if (stemTray.some(source => stemLicenseProblem(source.license))) return reject('请先为每份暂存文件填写有效来源与授权声明，再预览。');
  if (stemTray.some(source => source.derived && !preparedStemCompatible(source.preparationTarget))) return reject('存在与当前项目类型或 BPM 不符的准备结果；不会转换或改速。');
  const entries = empty.map((slot, index) => ({ slotId: slot.id, sourceId: stemTray[mode === 'repeat-four' ? slot.stem - 1 : index].id, previousLicense: stemInput(`${slot.id}-license`).value }));
  if (entries.some(entry => entry.previousLicense && entry.previousLicense !== stemTray.find(source => source.id === entry.sourceId)!.license)) {
    return reject('空槽中已有不同的授权声明。此次未分配任何文件；请逐槽核对并明确处理声明，不会覆盖。');
  }
  const expandedBytes = slots.reduce((sum, slot) => sum + (slot.file?.size || 0), 0) + entries.reduce((sum, entry) => sum + stemTray.find(source => source.id === entry.sourceId)!.file.size, 0);
  if (!Number.isSafeInteger(expandedBytes) || expandedBytes > STEM_UPLOAD_LIMIT) return reject('按实际复用次数展开后超过 16 MiB。此次未分配，不会自动缩减或合并素材。');
  element('stem-batch-summary').textContent = `将填写 ${entries.length} 个空槽，保留 ${slots.length - empty.length} 个已有槽；展开合计 ${expandedBytes} / ${STEM_UPLOAD_LIMIT} 字节。只是分配，不执行音源检查、上传或创建。`;
  const rows = entries.map(entry => {
    const slot = slots.find(slot => slot.id === entry.slotId)!, source = stemTray.find(source => source.id === entry.sourceId)!;
    const uses = slots.filter(slot => slot.source === source).length + entries.filter(item => item.sourceId === source.id).length;
    return node('li', '', `场景 ${slot.scene}「${stemInput(`stem-scene-${slot.scene}`).value}」/ 音源 ${slot.stem}「${stemInput(`${slot.id}-name`).value}」 ← #${source.id} · ${source.file.name} · ${source.file.size} 字节 · 此条目合计 ${uses} 槽复用。声明：${source.license}`);
  });
  element('stem-batch-preview-list').replaceChildren(...rows);
  stemBatchReview = { binding: captureStemSelection(), mode, entries };
  element('stem-create-error').hidden = true; renderStemBatch();
}
function applyStemBatch(): void {
  const review = stemBatchReview;
  if (!stemBatchAllowed() || !review || !ownsStemSelection(review.binding) || review.mode !== stemBatchMode() || !stemInput('stem-batch-ack').checked) { renderStemBatch(); return; }
  // Whole proposal is checked before the first write. No await or partial apply.
  if (review.entries.some(entry => {
    const slot = stemSlots().find(slot => slot.id === entry.slotId), source = stemTray.find(source => source.id === entry.sourceId);
    return !slot || slot.file || slot.source || !source || source.recoveryOnly || stemLicenseProblem(source.license) || stemInput(`${entry.slotId}-license`).value !== entry.previousLicense;
  })) { clearStemBatchReview(); renderStemBatch(); return; }
  for (const entry of review.entries) stemAssignments.set(entry.slotId, entry.sourceId);
  clearStemBatchReview(); stemBatchUndo = null; stemSelectionChanged();
  stemBatchUndo = { binding: captureStemSelection(), entries: review.entries }; renderStemBatch();
  element('stem-batch-status').textContent = `已分配 ${review.entries.length} 个原本空置的槽。请核对完整映射，再明确检查音源或创建项目。`;
}
function undoStemBatch(): void {
  const undo = stemBatchUndo;
  if (!stemBatchAllowed() || !undo || !ownsStemSelection(undo.binding)) { renderStemBatch(); return; }
  for (const entry of undo.entries) { stemAssignments.delete(entry.slotId); stemInput(`${entry.slotId}-license`).value = entry.previousLicense; }
  stemBatchUndo = null; clearStemBatchReview(); stemSelectionChanged();
  element('stem-batch-status').textContent = '已撤销刚才的批量分配，恢复原空槽与原声明。';
}
function renderStemCreation(): void {
  const retry = stemRetry();
  const stale = stemBinding !== null && stemBinding !== sessionEpoch;
  const disabled = stemControlsBlocked() || stale;
  element<HTMLButtonElement>('new-stem-project').disabled = stemControlsBlocked() || stemOpening || createOpening || ui.createDialog.open || ui.saveDialog.open || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.confirm.open;
  element<HTMLButtonElement>('confirm-stem-create').disabled = disabled || stemBinding === null || !stemCapability('create') || Boolean(retry && !isStemCreation(retry));
  element<HTMLButtonElement>('check-stems').disabled = disabled || stemBinding === null || !stemCapability('check-stems') || Boolean(retry && !isStemCheck(retry));
  element<HTMLButtonElement>('check-stems').textContent = isStemCheck(retry) ? '恢复音源检查' : '检查音源';
  renderStemTray(disabled, retry);
  renderStemCheck();
  renderStemBatch();
  element<HTMLButtonElement>('cancel-stem-create').disabled = Boolean(pending?.operationId);
  stemInput('stem-project-name').disabled = disabled || Boolean(retry);
  element<HTMLSelectElement>('stem-profile').disabled = disabled || Boolean(retry);
  element('stem-bpm-field').hidden = !stemTempoSelection();
  element<HTMLSelectElement>('stem-bpm').disabled = disabled || Boolean(retry) || !stemTempoSelection();
  stemInput('stem-license-all').disabled = disabled || Boolean(retry);
  element<HTMLButtonElement>('apply-stem-license').disabled = disabled || Boolean(retry);
  element<HTMLButtonElement>('clear-stem-files').disabled = disabled;
  for (let scene = 1; scene <= 4; scene++) stemInput(`stem-scene-${scene}`).disabled = disabled || Boolean(retry);
  let count = 0, bytes = 0;
  for (const slot of stemSlots()) {
    stemInput(`${slot.id}-file`).disabled = disabled || Boolean(slot.source);
    stemInput(`${slot.id}-file`).required = !slot.source;
    stemInput(`${slot.id}-name`).disabled = disabled || Boolean(retry);
    stemInput(`${slot.id}-license`).disabled = disabled || Boolean(retry);
    element<HTMLButtonElement>(`${slot.id}-clear`).disabled = disabled || !slot.file;
    if (slot.file) { count++; bytes += slot.file.size; }
    const expected = (retry?.body.manifest as StemUploadManifest | undefined)?.scenes?.[slot.scene - 1]?.stems?.[slot.stem - 1];
    element(`${slot.id}-file-status`).textContent = slot.file
      ? `${slot.source ? `${slot.source.derived ? '衍生文件' : '原始文件'} #${slot.source.id} · ` : ''}${slot.file.name} · ${slot.file.size} 字节`
      : expected ? `请重新选择原文件：${expected.filename} · ${expected.bytes} 字节` : '尚未分配 WAV';
  }
  const profile = element<HTMLSelectElement>('stem-profile').value;
  element('stem-format-hint').textContent = stemMeterSelection() ? '固定 6/8 · 3+3 分组 · 120 四分音符 BPM；16 个音乐源，每源精确四小节 288000 帧（6 秒），PCM16 单声道 48 kHz。16 槽展开合计最多 16 MiB。不变速、不裁剪、不补齐、不转换旧项目。' : stemTempoSelection()
    ? `4 场景 × 4 音源；PCM16 单声道 48 kHz，每个文件准确 ${STEM_TEMPO_LOOPS[element<HTMLSelectElement>('stem-bpm').value] ?? '（请选择支持的 BPM）'} 帧（4 小节）。16 槽展开合计最多 16 MiB。不会转换、裁剪、重采样或拉伸。`
    : '4 场景 × 4 音源；单声道 48 kHz、准确 8 秒（384000 帧）。16 槽展开合计最多 16 MiB。编码与质量由原生工具核验，不转换或裁剪。';
  element('stem-profile-hint').textContent = stemMeterSelection() ? '新建独立固定 6/8 作者项目。拍号、分组与 BPM 创建后不可改；仅在明确能力启用时可普通编排、撤销重做、保存重开、默认路线 Build。首片无 Cue、Stinger、Live、自定义试听、音源更新、继续编辑副本或外部导入导出。'+(!stemCapability('create')?' 本机未启用此新建能力。':'') : stemTempoSelection() ? '恒定速度 V3：显式选择 BPM，创建后不可更改。本机工具明确启用对应能力时，可编辑图与配器、布局、初始状态、增益，离线试听默认或自定义路线，以及创建音源更新或继续编辑副本；实际入口以服务与项目能力为准。不支持可变速度、Cue、Stinger、固定侧链或 Live。' : profile === 'graph-cue-v3'
    ? '出口 Cue V3：固定 120 BPM、960 PPQ、48 kHz（25 帧/tick），出口 Cue 2880–4608 tick。不是自由速度或通用时间线。'
    : profile === 'graph-v3' ? '普通 V3 状态图，不含出口 Cue 时间编辑。类型创建后固定，不转换当前项目。' : '请明确选择普通或出口 Cue V3，不会自动改用其他类型。';
  element('stem-selection-status').textContent = `${count} / 16 个音源已分配 · 来自 ${new Set(stemSlots().filter(slot => slot.source).map(slot => slot.source!.id)).size} 份暂存原始文件与 ${stemSlots().filter(slot => slot.file && !slot.source).length} 个手动选择 · 展开后 ${bytes} / ${STEM_UPLOAD_LIMIT} 字节（${(bytes / 1024 / 1024).toFixed(2)} / 16 MiB，每次复用都计入）。${bytes > STEM_UPLOAD_LIMIT ? '已超出 16 MiB，不能检查或创建。' : ''}${retry ? '原请求已保留；名称、类型与授权声明固定，请逐槽重选原文件后恢复。' : '请逐槽核对映射与授权声明。'}${bootstrap?.capabilities.graphBuildV3 === true ? '创建成功后再构建试听。' : '本机尚未启用 V3 构建运行能力。'}`;
  if (stale && stemDialog.open) stemError('当前工作副本已变化。请取消并重新打开窗口；不会切换项目类型或发送旧选择。');
}
function clearStemFiles(): void {
  stemSelectionEpoch++;
  element('stem-batch-status').textContent = '';
  for (const slot of stemSlots()) clearStemAssignment(slot.id);
  removeStemTraySources(new Set(stemTray.map(source => source.id)));
  stemInput('stem-tray-files').value = '';
  if (stemRetry()) stemPayloads.delete(stemRetry()!);
}
function dismissStemCreation(): void {
  element('stem-batch-status').textContent = '';
  // Cancel/Escape invalidates preparation, including outstanding File reads.
  // Once admitted, the noncancellable operation is tracked outside this modal.
  stemBinding = null;
  stemModalEpoch++;
  stemSelectionEpoch++;
  // Native dialog.close() queues its close event. Account for our own close
  // now, so that delayed event cannot invalidate a creation's saved selection.
  if (stemDialog.open) { stemProgrammaticCloses++; stemDialog.close(); }
  renderStemCreation();
}
async function showStemCreation(current: () => boolean = () => true): Promise<void> {
  if (stemControlsBlocked() || stemOpening || createOpening || stemDialog.open || ui.confirm.open || ui.saveDialog.open || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.createDialog.open) return;
  stemOpening = true;
  const epoch = sessionEpoch, retry = stemRetry();
  try {
    if (!retry && !await confirmLeave('当前配器还有未另存修改。用自己的音源创建成功后会打开新的独立项目，原项目不会被覆盖。', '继续选择音源')) return;
    if (!current() || epoch !== sessionEpoch || stemControlsBlocked() || pending !== retry) return;
    if (retry) {
      const manifest = retry.body.manifest as StemUploadManifest;
      if (!validStemManifestProfile(manifest) || manifest.scenes?.length !== 4 || manifest.scenes.some(scene => scene.stems?.length !== 4)) {
        setNotice('原音源请求的映射记录无法读取。已保留请求，请核对原服务输出与回执，不要重复创建。', 'warning'); return;
      }
      stemInput('stem-project-name').value = String(retry.body.name);
      element<HTMLSelectElement>('stem-profile').value = manifest.profile;
      element<HTMLSelectElement>('stem-bpm').value = String(manifest.bpm ?? 120);
      for (let scene = 1; scene <= 4; scene++) {
        stemInput(`stem-scene-${scene}`).value = manifest.scenes[scene - 1].name;
        for (let stem = 1; stem <= 4; stem++) {
          const source = manifest.scenes[scene - 1].stems[stem - 1];
          stemInput(`stem-${scene}-${stem}-name`).value = source.name;
          stemInput(`stem-${scene}-${stem}-license`).value = source.license;
        }
      }
    }
    stemBinding = epoch;
    stemModalEpoch++;
    element('stem-create-error').hidden = true;
    renderStemCreation();
    stemDialog.showModal();
    stemInput(retry ? 'stem-1-1-file' : 'stem-project-name').focus();
  } finally { stemOpening = false; render(); }
}
// Destination ownership is captured before the authenticated derived-byte read.
// No FileList mutation, automatic assignment, declaration inference or submission.
function capturePreparedHandoff(destination: PreparedDestination, preparationTarget: PreparationTarget): (file: File, current: () => boolean) => Promise<void | (() => void)> {
  const epoch = sessionEpoch, instance = recovery?.instanceId, documentIdentity = draftDocumentIdentity(session);
  const mediaOwner = mediaBinding, mediaSelection = mediaSelectionEpoch;
  const stemOwner = stemDialog.open ? captureStemSelection() : null;
  const stemIntake = JSON.stringify([element<HTMLSelectElement>('stem-profile').value, element<HTMLSelectElement>('stem-bpm').value]);
  const mediaWasOpen = mediaDialog.open;
  const target = element<HTMLSelectElement>('media-update-sound').value;
  const baseValid = (): boolean => connected && !recoveryUnavailable && instance === recovery?.instanceId && epoch === sessionEpoch && documentIdentity === draftDocumentIdentity(session) && !pending;
  const problem = (): string | null => {
    if (!baseValid()) return '工作副本或服务已变化，未接收文件。请重新核对目标。';
    if (destination === 'stems') {
      if (stemIntake !== JSON.stringify([element<HTMLSelectElement>('stem-profile').value, element<HTMLSelectElement>('stem-bpm').value])) return '项目类型或 BPM 已变化，未添加文件。';
      if (!preparedStemCompatible(preparationTarget)) return '预处理目标与新建项目类型或 BPM 不符；未添加文件，也未改变项目选择。';
      if (mediaDialog.open || !stemCapability('create') || (stemOwner && (!stemDialog.open || !ownsStemSelection(stemOwner))) || (!stemOwner && stemDialog.open)) return '新建表单已变化或另一个表单仍打开，未添加文件。';
      if (stemTray.length >= 16) return '暂存区已满；请先明确移除不需要的条目，不会覆盖现有文件。';
    } else {
      const tempo = session?.draft.schema === 'bugu.sme.web-draft/v3' ? session.draft.constant_tempo : undefined;
      const compatible = tempo ? sameConstantTempo(tempo, tempo) && preparationTarget.profile === 'mono48k-four-bar-constant-tempo/v1' && preparationTarget.bpm === tempo.bpm && preparationTarget.frames === tempo.loop_frames
        : preparationTarget.profile === 'mono48k-eight-second/v1' && preparationTarget.frames === 384000 && preparationTarget.bpm === undefined;
      if (!compatible) return '预处理目标与音源更新项目类型或 BPM 不符；未接收文件。';
      if (stemDialog.open || mediaProblem() || (mediaWasOpen && (!mediaDialog.open || mediaBinding !== mediaOwner || !mediaOwner || !ownsCheckpoint(mediaOwner) || mediaSelectionEpoch !== mediaSelection || element<HTMLSelectElement>('media-update-sound').value !== target)) || (!mediaWasOpen && mediaDialog.open)) return '音源更新目标已变化或不可用，未接收文件。';
      if (mediaWasOpen && (mediaPreparedFile || element<HTMLInputElement>('media-update-file').files?.[0] || element<HTMLInputElement>('media-update-license').value)) return '音源更新已有文件或声明。请先取消并重新打开表单，不会覆盖现有选择。';
    }
    return null;
  };
  const initialProblem = problem(); if (initialProblem) throw new Error(initialProblem);
  return async (file, current) => {
    if (!current()) return;
    const issue = problem(); if (issue) throw new Error(issue);
    let focusDestination: () => void;
    if (destination === 'stems') {
      if (!stemOwner) await showStemCreation(() => current() && baseValid() && stemIntake === JSON.stringify([element<HTMLSelectElement>('stem-profile').value, element<HTMLSelectElement>('stem-bpm').value]));
      if (stemIntake !== JSON.stringify([element<HTMLSelectElement>('stem-profile').value, element<HTMLSelectElement>('stem-bpm').value])) throw new Error('项目类型或 BPM 已变化，未添加文件。');
      if (!current() || !baseValid() || !stemTrayEditable() || stemRetry()) throw new Error('新建表单未接收文件；原有选择保持不变。');
      addStemTrayFiles([file], true, preparationTarget);
      // Blank declaration deliberately requires a new, explicit review.
      const added = stemTray[stemTray.length - 1];
      added.row.append(node('p', 'field-hint', '衍生 prepared.wav（非无损）。项目只绑定此 WAV；原始录音与转换证据请另存准备包。请填写声明并逐槽明确分配。'));
      focusDestination = () => { if (baseValid() && stemDialog.open) added.declaration.focus(); };
    } else {
      if (!mediaWasOpen) showMedia();
      if (!current() || !baseValid() || !mediaDialog.open || !mediaBinding || !ownsCheckpoint(mediaBinding) || isBusy()) throw new Error('音源更新表单未接收文件，请重新核对目标。');
      mediaPreparedFile = file;
      element<HTMLInputElement>('media-update-license').value = '';
      invalidateMediaSelection();
      element<HTMLInputElement>('media-update-file').required = false;
      focusDestination = () => { if (baseValid() && mediaDialog.open) element<HTMLInputElement>('media-update-license').focus(); };
    }
    render();
    return focusDestination;
  };
}
function validStemText(value: string, maxBytes: number): boolean {
  const bytes = new TextEncoder().encode(value);
  return value.length > 0 && bytes.byteLength <= maxBytes && !/\p{Cc}/u.test(value) && new TextDecoder().decode(bytes) === value;
}
function stemLicenseProblem(value: string): boolean {
  return value !== value.trim() || !validStemText(value, 1024);
}
async function stemSha256(data: ArrayBuffer): Promise<string> {
  const bytes = new Uint8Array(await crypto.subtle.digest('SHA-256', data));
  return [...bytes].map(value => value.toString(16).padStart(2, '0')).join('');
}
async function createFromStems(kind: 'create' | 'check-stems' = 'create'): Promise<void> {
  // Both actions use exactly the same manifest, byte preparation and transport.
  // Enter submits creation only; an unresolved check cannot become a creation.
  if (!stemDialog.open || stemBinding === null || stemControlsBlocked() || !stemCapability(kind)) return;
  if (stemBinding !== sessionEpoch) { stemError('当前工作副本已变化，请取消并重新打开窗口。'); return; }
  const retry = stemRetry(), epoch = sessionEpoch, selection = stemSelectionEpoch, modal = stemModalEpoch;
  if (retry && retry.kind !== kind) return;
  const slots = stemSlots(), metadata = stemMetadata();
  const owned = (): boolean => stemDialog.open && stemBinding === epoch && sessionEpoch === epoch &&
    selection === stemSelectionEpoch && modal === stemModalEpoch && pending === retry &&
    metadata === stemMetadata() && stemSlots().every((slot, index) => slot.file === slots[index].file) &&
    !loading && !polling && !submitting && !anyLiveActive() && !session?.locked && stemCapability(kind);
  stemPreparing = true;
  clearStemCheckFeedback();
  element('stem-create-error').hidden = true;
  render();
  try {
    const name = stemInput('stem-project-name').value;
    const problem = nameError(name);
    if (problem) throw new Error(problem);
    const profile = element<HTMLSelectElement>('stem-profile').value;
    if (profile !== 'graph-v3' && profile !== 'graph-cue-v3' && profile !== 'graph-constant-tempo-v3' && profile !== 'graph-fixed-meter-v3') throw new Error('请明确选择普通、出口 Cue 或恒定速度 V3 项目类型。');
    const bpm = element<HTMLSelectElement>('stem-bpm').value;
    if (stemTempoSelection() && !Object.hasOwn(STEM_TEMPO_LOOPS, bpm)) throw new Error('请选择支持的整数 BPM：120、125、128、144 或 150。');
    if (slots.some(slot => slot.source?.derived && !preparedStemCompatible(slot.source.preparationTarget))) throw new Error('已分配衍生文件的预处理目标不匹配当前项目类型或 BPM。请移除分配并选择匹配素材。');
    const manifest: StemUploadManifest = { schema: stemMeterSelection() ? 'bugu.sme.stem-upload/fixed-meter-v1' : stemTempoSelection() ? 'bugu.sme.stem-upload/constant-tempo-v1' : 'bugu.sme.stem-upload/v1', profile, ...(stemMeterSelection()?{bpm:120,bpm_unit:'quarter' as const,meter_numerator:6 as const,meter_denominator:8 as const,beat_groups:[3,3] as [3,3]}:stemTempoSelection() ? { bpm: Number(bpm) } : {}), scenes: [] };
    const sceneNames = new Set<string>();
    let sourceBytes = 0;
    for (let scene = 1; scene <= 4; scene++) {
      const sceneName = stemInput(`stem-scene-${scene}`).value;
      if (!/^[A-Za-z][A-Za-z0-9_-]{0,31}$/.test(sceneName) || sceneNames.has(sceneName)) throw new Error('场景名称必须唯一，使用字母开头的 1–32 个 ASCII 字母、数字、下划线或连字符。');
      sceneNames.add(sceneName);
      const entry: StemUploadManifest['scenes'][number] = { name: sceneName, stems: [] };
      const names = new Set<string>();
      for (const slot of slots.filter(value => value.scene === scene)) {
        const stemName = stemInput(`${slot.id}-name`).value, license = stemInput(`${slot.id}-license`).value;
        if (!/^[A-Za-z][A-Za-z0-9_-]{0,31}$/.test(stemName) || names.has(stemName)) throw new Error(`场景 ${scene} 的音源名称必须在场景内唯一，使用字母开头的 1–32 个 ASCII 字母、数字、下划线或连字符。`);
        names.add(stemName);
        if (stemLicenseProblem(license)) throw new Error(`请为场景 ${scene} 音源 ${slot.stem} 填写真实授权声明（不超过 1024 UTF-8 字节，无控制字符或首尾空格）。`);
        const file = slot.file;
        if (!file || !/\.wav$/i.test(file.name) || /[\\/]/.test(file.name) || !validStemText(file.name, 255) || !Number.isSafeInteger(file.size) || file.size <= 0) throw new Error(`请为场景 ${scene} 音源 ${slot.stem} 明确选择一个有效命名的非空 WAV 文件。`);
        sourceBytes += file.size;
        if (sourceBytes > STEM_UPLOAD_LIMIT) throw new Error('16 槽展开后的 WAV 合计不得超过 16 MiB；每次复用都计入。不会自动转换或压缩。');
        entry.stems.push({ name: stemName, filename: file.name, bytes: file.size, sha256: '', license });
      }
      manifest.scenes.push(entry);
    }
    const buffers: Uint8Array[] = [];
    const prepared = new Map<File, { bytes: Uint8Array; sha256: string }>();
    for (const slot of slots) {
      const cached = prepared.get(slot.file!);
      if (cached) { manifest.scenes[slot.scene - 1].stems[slot.stem - 1].sha256 = cached.sha256; buffers.push(cached.bytes); continue; }
      const data = await slot.file!.arrayBuffer();
      if (!owned()) return;
      const bytes = new Uint8Array(data);
      if (bytes.byteLength !== slot.file!.size || bytes.length < 12 ||
          String.fromCharCode(...bytes.slice(0, 4)) !== 'RIFF' || String.fromCharCode(...bytes.slice(8, 12)) !== 'WAVE' || new DataView(data).getUint32(4, true) !== bytes.byteLength - 8) throw new Error(`场景 ${slot.scene} 音源 ${slot.stem} 不是可识别的 RIFF WAV；原生工具将进一步核验准确格式与质量。`);
      manifest.scenes[slot.scene - 1].stems[slot.stem - 1].sha256 = await stemSha256(data);
      if (!owned()) return;
      prepared.set(slot.file!, { bytes, sha256: manifest.scenes[slot.scene - 1].stems[slot.stem - 1].sha256 });
      buffers.push(bytes);
    }
    const json = new TextEncoder().encode(JSON.stringify(manifest));
    const total = 12 + json.byteLength + sourceBytes;
    if (json.byteLength > 64 * 1024) throw new Error('音源清单不得超过 64 KiB。');
    const payload = new Uint8Array(total);
    payload.set(new TextEncoder().encode('BUGUSTM1'));
    new DataView(payload.buffer).setUint32(8, json.byteLength, true);
    payload.set(json, 12);
    let offset = 12 + json.byteLength;
    for (const bytes of buffers) { payload.set(bytes, offset); offset += bytes.byteLength; }
    const hash = await stemSha256(payload.buffer);
    if (!owned()) return;
    if (recoveryUnavailable || !recovery?.instanceId) await refreshRecovery();
    if (!owned()) return;
    if (recoveryUnavailable || !recovery?.instanceId) throw new Error('尚不能确认本地服务身份，未发送音源请求。');
    if (retry) {
      if (retry.body.archiveSha256 !== hash || retry.body.archiveBytes !== payload.byteLength || retry.body.name !== name) throw new Error('所选音源、映射、类型或授权声明与原请求不符。请逐槽重新选择原文件；原请求仍保留。');
      stemPayloads.set(retry, payload);
      if (!stemOwners.has(retry)) stemOwners.set(retry, epoch);
    } else {
      pending = {
        kind, serverInstanceId: recovery.instanceId, requestId: requestId(),
        path: kind === 'check-stems' ? '/api/projects/check-stems' : '/api/projects/from-stems',
        body: { name, manifest, archiveSha256: hash, archiveBytes: payload.byteLength, instanceId: recovery.instanceId },
        operationId: null, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false,
      };
      stemPayloads.set(pending, payload);
      stemOwners.set(pending, epoch);
      if (kind === 'create') { clearPortableExport(); clearRuntimeExport(); }
      savePending();
    }
    if (kind === 'create') dismissStemCreation();
    stemSelections.set(pending!, captureStemSelection());
    await submitPending();
  } catch (error) { if (owned()) stemError(errorText(error)); }
  finally { stemPreparing = false; render(); }
}
async function submitStemUpload(operation: Pending): Promise<{ operationId: string }> {
  const payload = stemPayloads.get(operation);
  if (!payload) throw new Error('刷新后 WAV 不会保存在浏览器中。原请求已保留，请打开「从自己的 WAV 新建」逐槽重选原文件。');
  const response = await fetch(operation.path, {
    method: 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store',
    headers: {
      'Content-Type': 'application/octet-stream', 'X-Bugu-Token': token, 'X-Bugu-Request-Id': operation.requestId,
      'X-Bugu-Import-Name': encodeURIComponent(String(operation.body.name)), 'X-Bugu-Archive-Sha256': String(operation.body.archiveSha256),
      'X-Bugu-Archive-Bytes': String(operation.body.archiveBytes), 'X-Bugu-Instance-Id': String(operation.body.instanceId),
    }, body: payload,
  });
  let value: { operationId?: string; error?: { code?: string; message?: string } };
  try { value = await response.json(); } catch { throw new ApiError(response.status, 'invalid_response', '音源请求响应无法读取，原请求已保留。'); }
  if (!response.ok) throw new ApiError(response.status, value.error?.code || 'request_failed', value.error?.message || '音源请求被拒绝。');
  if (!value.operationId || typeof value.operationId !== 'string') throw new ApiError(response.status, 'invalid_response', '音源请求响应缺少操作标识，原请求已保留。');
  connected = true;
  return { operationId: value.operationId };
}

function boundStemCheck(result: OperationSnapshot, operation: Pending): OperationSnapshot['stemCheck'] {
  const check = result.stemCheck;
  const manifest = operation.body.manifest as StemUploadManifest | undefined;
  const sourceBytes = manifest?.scenes?.reduce((total, scene) => total + scene.stems.reduce((sum, stem) => sum + stem.bytes, 0), 0);
  if (!check || check.schema !== 'bugu.sme.web-stem-check/v1' || !['passed', 'failed'].includes(check.status) ||
      check.archiveSha256 !== operation.body.archiveSha256 || !/^[a-f0-9]{64}$/.test(check.recipeSha256) ||
      check.sourceCount !== 16 || check.sourceBytes !== sourceBytes) return undefined;
  return check;
}
function stemIssueSlot(check: StemCheck | undefined): { scene: number; stem: number } | null {
  if (check?.status !== 'failed') return null;
  const scene = check.issue?.sceneIndex, stem = check.issue?.stemIndex;
  if (typeof scene !== 'number' || typeof stem !== 'number' || !Number.isInteger(scene) || !Number.isInteger(stem) ||
      scene < 0 || scene >= 4 || stem < 0 || stem >= 4) return null;
  return { scene, stem };
}
function stemCheckMessage(check: StemCheck, operation: Pending): string {
  const manifest = operation.body.manifest as StemUploadManifest;
  if (check.status === 'passed') {
    const profile = manifest.profile === 'graph-fixed-meter-v3' ? '固定 6/8 · 3+3 · 120 四分音符 BPM · 288000 帧' : manifest.profile === 'graph-constant-tempo-v3' ? `恒定速度 V3 · ${manifest.bpm} BPM` : manifest.profile === 'graph-cue-v3' ? '出口 Cue V3' : '普通 V3';
    return `全部 16 个音源已通过原生检查，与当前 ${profile} 固定规格兼容。仅检查音源，未创建项目或工作副本；创建时仍会重新检查。`;
  }
  const issue = check.issue;
  const slot = stemIssueSlot(check);
  const scene = slot ? manifest.scenes[slot.scene] : undefined;
  const source = slot ? scene?.stems[slot.stem] : undefined;
  // Resolve indices against the submitted manifest, never the editable form.
  const target = slot && scene && source ? `场景 ${slot.scene + 1}（${scene.name}）· 音源 ${slot.stem + 1}（${source.name}，${source.filename}）` : '本次音源检查';
  const detail = issue ? `${issue.message}${issue.field ? `（字段：${issue.field}）` : ''} [${issue.code}]` : '服务未提供具体失败项。';
  const action = source ? '请按上方固定格式修正或替换该文件，再点击「检查音源」。仅报告首先失败项，其余音源尚未确认全部通过。' : '请核对项目类型、映射与源文件后重新检查，尚未确认全部音源通过。';
  return `${isStemCreation(operation) ? '创建前检查未通过，未发布项目。' : '音源检查未通过。'}${target}：${detail} ${action}`;
}
async function finishStemPreflight(result: OperationSnapshot, operation: Pending): Promise<void> {
  const binding = stemSelections.get(operation);
  const check = boundStemCheck(result, operation);
  const passed = result.status === 'succeeded' && check?.status === 'passed' && result.receiptStatus === 'persisted';
  const message = check?.status === 'failed' || passed ? stemCheckMessage(check!, operation) :
    `音源检查未确认通过。${result.diagnostics[0]?.message || '返回的检查证据不完整或与本次选择不符，请查看诊断后重新检查。'}`;
  stemPayloads.delete(operation);
  pending = null;
  savePending();
  for (const [index, diagnostic] of result.diagnostics.entries()) {
    const key = `${result.id}:${index}`;
    if (!operationDiagnosticIds.has(key)) {
      operationDiagnosticIds.add(key);
      log(diagnostic.message, diagnostic.code, passed ? 'info' : 'error', diagnostic.details);
    }
  }
  await refreshRecovery();
  const owned = ownsStemSelection(binding);
  if (owned && !ui.confirm.open && !ui.saveDialog.open && !ui.createDialog.open) {
    stemCheckFeedback = { binding, ...(check ? { result: check } : {}), message, passed };
    stemBinding = binding.session;
    element('stem-create-error').hidden = true;
    if (!stemDialog.open) stemDialog.showModal();
    const issueSlot = stemIssueSlot(check);
    if (issueSlot) {
      const id = `stem-${issueSlot.scene + 1}-${issueSlot.stem + 1}`;
      element(`${id}-${stemAssignments.has(id) ? 'source' : 'file'}`).focus();
    }
    setNotice(message, passed ? 'success' : 'error');
  } else {
    // A late response or reload may describe an old selection, not the form
    // currently on screen. Keep its exact diagnostic in history only.
    setNotice('先前提交的音源检查已结束，详情已保留。当前选择或工作副本已变化，未套用旧检查结果；请为当前选择重新检查。', 'warning');
  }
  log(message, passed ? 'stem_check_passed' : check?.status === 'failed' ? 'stem_check_failed' : 'stem_check_unconfirmed', passed ? 'info' : 'error');
  if (result.receiptStatus === 'failed') {
    element('receipt-warning-text').textContent = '音源检查回执未成功持久化。检查证据尚不完整，请保留原始日志并核对本地存储问题。';
    element('receipt-warning').hidden = false;
  }
  render();
}

function renderPortableImport(): void {
  const retrying = pending?.kind === 'import' && !pending.operationId;
  const disabled = importPreparing || loading || polling || Boolean(submitting) || (!retrying && isBusy()) || (bootstrap?.capabilities.portableProjectImportV3 !== true && bootstrap?.capabilities.constantTempoStingerPortableV1 !== true);
  element<HTMLInputElement>('import-file').disabled = disabled;
  element<HTMLInputElement>('import-name').disabled = disabled || retrying;
  element<HTMLButtonElement>('import-project').disabled = disabled;
  element('import-status').textContent = retrying ? '原请求已保留。重新选择同一 ZIP 并点击导入，核对摘要后使用原请求标识恢复；不要重复创建项目。' : '仅支持本机 ZIP（最多 32 MiB）。导入后需重新构建试听，包内 WAV 不会自动播放。';
}
async function importProject(): Promise<void> {
  const retry = pending?.kind === 'import' && !pending.operationId ? pending : null;
  if (importPreparing || loading || polling || submitting || (!retry && isBusy()) || (bootstrap?.capabilities.portableProjectImportV3 !== true && bootstrap?.capabilities.constantTempoStingerPortableV1 !== true)) return;
  const file = element<HTMLInputElement>('import-file').files?.[0];
  const name = retry ? String(retry.body.name) : element<HTMLInputElement>('import-name').value.trim();
  if (!file || !/\.zip$/i.test(file.name) || file.size <= 0 || file.size > 32 * 1024 * 1024) { setNotice('请选择非空 ZIP 文件，大小不得超过 32 MiB。', 'warning'); return; }
  if (!/^[A-Za-z0-9][A-Za-z0-9 _-]{0,47}$/.test(name)) { setNotice('请输入 1–48 个 ASCII 字母、数字、空格、下划线或连字符，以字母或数字开头。', 'warning'); return; }
  const epoch = sessionEpoch, selection = importSelectionEpoch;
  const owned = (): boolean => epoch === sessionEpoch && selection === importSelectionEpoch && pending === retry;
  importPreparing = true; render();
  try {
    if (!retry && !await confirmLeave('当前配器还有未另存修改。导入成功后会切换到新的独立项目，原项目不会被覆盖。', '继续导入')) return;
    if (!owned()) return;
    const data = await file.arrayBuffer();
    if (!owned()) return;
    if (data.byteLength !== file.size || new Uint8Array(data)[0] !== 80 || new Uint8Array(data)[1] !== 75) throw new Error('文件不是有效 ZIP。');
    const hash = [...new Uint8Array(await crypto.subtle.digest('SHA-256', data))].map(value => value.toString(16).padStart(2, '0')).join('');
    if (!owned()) return;
    if (recoveryUnavailable || !recovery?.instanceId) await refreshRecovery();
    if (!owned()) return;
    if (recoveryUnavailable || !recovery?.instanceId) throw new Error('尚不能确认本地服务身份，未发送导入。');
    if (retry) {
      if (retry.body.archiveSha256 !== hash || retry.body.archiveBytes !== file.size) throw new Error('所选 ZIP 与原请求的摘要或大小不符。原请求仍保留，请选择原文件。');
      importFiles.set(retry, file);
    } else {
      pending = { kind: 'import', serverInstanceId: recovery.instanceId, requestId: requestId(), path: '/api/projects/import', body: { name, archiveSha256: hash, archiveBytes: file.size, instanceId: recovery.instanceId }, operationId: null, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false };
      importFiles.set(pending, file); importOwners.set(pending, epoch); clearPortableExport(); clearRuntimeExport(); savePending();
    }
    await submitPending();
  } catch (error) { if (owned()) setNotice(errorText(error), 'warning'); }
  finally { importPreparing = false; render(); }
}
async function submitImport(operation: Pending): Promise<{ operationId: string }> {
  const file = importFiles.get(operation);
  if (!file) throw new Error('刷新后 ZIP 不会保存在浏览器中。原请求已保留，请重新选择同一文件，或核对原服务的输出与回执。');
  const response = await fetch('/api/projects/import', {
    method: 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store',
    headers: { 'Content-Type': 'application/zip', 'X-Bugu-Token': token, 'X-Bugu-Request-Id': operation.requestId,
      'X-Bugu-Import-Name': encodeURIComponent(String(operation.body.name)), 'X-Bugu-Archive-Sha256': String(operation.body.archiveSha256),
      'X-Bugu-Archive-Bytes': String(operation.body.archiveBytes), 'X-Bugu-Instance-Id': String(operation.body.instanceId) }, body: file,
  });
  let value: { operationId?: string; error?: { code?: string; message?: string } };
  try { value = await response.json(); } catch { throw new ApiError(response.status, 'invalid_response', '导入响应无法读取，原请求已保留。'); }
  if (!response.ok) throw new ApiError(response.status, value.error?.code || 'request_failed', value.error?.message || '导入请求被拒绝。');
  if (!value.operationId || typeof value.operationId !== 'string') throw new ApiError(response.status, 'invalid_response', '导入响应缺少操作标识，原请求已保留。');
  connected = true;
  return { operationId: value.operationId };
}
function portableBinding(): string {
  return session ? JSON.stringify([sessionEpoch, session.id, session.revision, session.draft.draft_sha256,
    session.draft.schema === 'bugu.sme.web-draft/v3' ? session.draft.policy_sha256 : '', session.artifact?.id, routeAudition.fingerprint()]) : '';
}
function clearPortableExport(): void {
  exportRequest?.abort(); exportRequest = null; exportLoading = false;
  if (exportUrl) URL.revokeObjectURL(exportUrl);
  exportUrl = null; exportFilename = ''; exportReadyBinding = '';
}
function portableExportProblem(): string | null {
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  if(session?.draft.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(session.draft))return '此 Authored Timing 项目仅开放运行资源交付，不支持可编辑项目 ZIP。';
  if (!(session?.draft.schema === 'bugu.sme.web-draft/v3' && isConstantTempoStinger(session.draft)) && bootstrap?.capabilities.portableProjectExportV3 !== true) return '本机未启用可携带项目导出。';
  if (!session) return '请先打开项目。';
  const draft = session.draft;
  if (draft.schema === 'bugu.sme.web-draft/v3' && usesConstantTempoStinger(draft) && (!isConstantTempoStinger(draft) || bootstrap?.capabilities.constantTempoStingerPortableV1 !== true)) return '本机未启用恒定速度 Stinger 的此项导出。';
  if (draft.schema !== 'bugu.sme.web-draft/v3' || (draft.stinger_overlay && !isConstantTempoStinger(draft)) || draft.fixed_sidechain) return '仅支持普通与出口 Cue V3 状态图；不支持 V1/V2 或组合项目。';
  if (isDraftAudio(session.artifact)) return '当前草稿试听不能导出，即使草稿未修改。请另存所需版本并使用原有构建试听，再导出项目包。';
  if (!session.saved || draft.dirty) return '请先另存当前版本，再构建 WAV。';
  if (!session.artifact || !artifactMatchesSelection(session.artifact)) return '请先为当前版本与所选路线构建 WAV。';
  return null;
}
function renderPortableExport(): void {
  if (exportReadyBinding && exportReadyBinding !== portableBinding()) clearPortableExport();
  const problem = portableExportProblem();
  const button = element<HTMLButtonElement>('export-project');
  button.disabled = Boolean(problem) || isBusy() || exportLoading || !connected;
  button.title = problem || '打包可编辑项目、媒体、历史与当前构建 WAV；不修改项目。';
  element('export-status').textContent = exportLoading ? '正在读取并核对 ZIP…' : problem || (exportUrl ? 'ZIP 已核验，点击下载保存到本机。' : '可导出：可编辑项目、媒体、历史与匹配 WAV。');
  const route = session?.artifact?.routeAudition;
  element('export-route').textContent = session?.draft.schema === 'bugu.sme.web-draft/v3'
    ? `保存的默认路线：${session.draft.route.state_ids.join(' → ')}。${route ? `WAV ${route.mode === 'custom' ? '临时自定义' : '默认'}路线：${route.stateIds.join(' → ')}。` : ''}临时路线仅记录在试听产物中，不替换项目默认路线。` : '';
  const download = element<HTMLButtonElement>('download-project');
  download.hidden = !exportUrl; download.disabled = !exportUrl || isBusy() || Boolean(problem) || !connected;
}
async function loadPortableExport(artifact: PortableExport, binding: string): Promise<void> {
  if (binding !== portableBinding() || portableExportProblem()) return;
  clearPortableExport(); exportReadyBinding = binding; exportLoading = true;
  const controller = new AbortController(); exportRequest = controller; render();
  const owned = (): boolean => exportRequest === controller && !controller.signal.aborted && binding === portableBinding() && !portableExportProblem();
  try {
    if (artifact.mediaType !== 'application/zip' || !Number.isSafeInteger(artifact.bytes) || artifact.bytes <= 0 || artifact.bytes > Math.min(32 * 1024 * 1024, bootstrap?.limits.exportBytes ?? 32 * 1024 * 1024)
      || !/^[a-f0-9]{64}$/.test(artifact.sha256) || !/^[A-Za-z0-9][A-Za-z0-9._ -]{0,119}\.zip$/.test(artifact.filename)
      || artifact.revision !== session!.revision || artifact.sourceSha256 !== session!.draft.draft_sha256 || artifact.artifactId !== session!.artifact!.id) throw new Error('ZIP 记录与当前项目不一致或超出下载上限。');
    const response = await fetch(`/api/exports/${encodeURIComponent(artifact.id)}`, { mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: { 'X-Bugu-Token': token }, signal: controller.signal });
    if (!response.ok) throw new Error(`无法读取 ZIP（${response.status}）。`);
    const length = response.headers.get('Content-Length'), encoding = response.headers.get('Content-Encoding');
    if (!length || !/^[1-9][0-9]*$/.test(length) || Number(length) !== artifact.bytes
      || (encoding !== null && encoding.toLowerCase() !== 'identity') || response.headers.get('Transfer-Encoding') !== null) throw new Error('ZIP 响应长度或编码与导出记录不一致。');
    const data = new Uint8Array(await response.arrayBuffer());
    if (data.byteLength !== artifact.bytes) throw new Error('ZIP 长度与导出记录不一致。');
    const digest = [...new Uint8Array(await crypto.subtle.digest('SHA-256', data))].map(value => value.toString(16).padStart(2, '0')).join('');
    if (digest !== artifact.sha256) throw new Error('ZIP 哈希与导出记录不一致。');
    if (!owned()) return;
    exportUrl = URL.createObjectURL(new Blob([data], { type: 'application/zip' })); exportFilename = artifact.filename;
    setNotice('可携带项目 ZIP 已核验。点击“下载 ZIP”保存；解压后按说明在本地启动配置中登记项目。');
  } catch (error) {
    if (!owned()) return;
    controller.abort(); setNotice(`项目包下载准备失败：${errorText(error)}`, 'error'); log(errorText(error), 'export_download_failed', 'error');
  } finally { if (exportRequest === controller) { exportRequest = null; exportLoading = false; } render(); }
}

let qualityEpoch = 0;
const qualityBindings = new WeakMap<Pending, string>();
let qualityReport: BuildQualityReview | null = null;
let qualityReadyBinding = '';
let qualityUrl: string | null = null;
function qualityBinding(): string {
  return session ? JSON.stringify([qualityEpoch, sessionEpoch, session.id, session.revision, session.draft, session.artifact, routeAudition.fingerprint()]) : '';
}
function invalidateBuildQuality(): void {
  qualityEpoch++;
  if (pending?.kind === 'inspect-build') qualityBindings.delete(pending);
  qualityReport = null; qualityReadyBinding = '';
  if (qualityUrl) URL.revokeObjectURL(qualityUrl);
  qualityUrl = null;
  element('build-quality-report').replaceChildren();
}
function buildQualityProblem(): string | null {
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  if (bootstrap?.capabilities.buildQualityV1 !== true) return '本机未启用构建质量检查。';
  if (!session) return '请先打开项目。';
  const draft = session.draft;
  if (draft.schema !== 'bugu.sme.web-draft/v3' || draft.stinger_overlay || draft.fixed_sidechain) return '仅支持普通与出口 Cue V3；组合与旧版项目不可用。';
  if (!session.saved || draft.dirty) return '请先另存当前版本，再构建试听。';
  if (session.artifact?.draftAudition || session.artifact?.overlay || session.artifact?.sidechain) return '草稿试听与组合产物不可检查，请使用已保存版本的普通 Build。';
  if (!session.artifact?.routeAudition || !artifactMatchesSelection(session.artifact)) return '请先为当前已保存版本与所选路线构建试听。';
  return null;
}
function renderBuildQuality(): void {
  const binding = qualityBinding(), problem = buildQualityProblem();
  const waitingBinding = pending?.kind === 'inspect-build' ? qualityBindings.get(pending) : null;
  if ((qualityReadyBinding && qualityReadyBinding !== binding) || (waitingBinding && waitingBinding !== binding) || ((!connected || problem) && (qualityReport || waitingBinding))) invalidateBuildQuality();
  element<HTMLButtonElement>('inspect-build').disabled = Boolean(problem) || isBusy() || !connected;
  element<HTMLButtonElement>('dismiss-build-quality').disabled = !qualityReport && !waitingBinding;
  const download = element<HTMLButtonElement>('download-build-quality');
  download.hidden = !qualityReport; download.disabled = !qualityReport || Boolean(problem) || isBusy() || !connected;
  element('build-quality-report').hidden = !qualityReport;
  element('build-quality-status').textContent = !connected ? '连接已中断，旧审阅已失效。' : problem || (qualityReport ? '已核对结构与当前 Build 身份；展开各音源查看保存的数据。点击下载质量 JSON 保存此审阅。' : waitingBinding ? '正在检查现有 compiled bank，未重新构建。' : '当前已保存 Build 可检查。检查结果不会自动下载或改变项目。');
}
function qualityMetricText(metric: QualityMetric, unit = ''): string {
  const labels = { unavailable: '不可用', silence: '静音', insufficient_duration: '时长不足', not_requested: '未请求' };
  return metric.state === 'measured' && metric.value !== null ? `${metric.value}${unit}` : labels[metric.state as keyof typeof labels] || '不可用';
}
function qualityIssues(mask: number): string {
  const labels = ['DC 偏移', 'Loop 接缝', 'Loop 斜率', 'Loop DC', 'LUFS 范围', 'True peak', 'Loop 时长不足', '响度不可用', '缺少测量'];
  return `${mask} (${labels.filter((_, bit) => mask & (1 << bit)).join('、') || '无'})`;
}
function qualityStage(stage: QualityStageReview, label: string): HTMLElement {
  const section = node('section', 'quality-stage');
  section.append(node('h4', '', label), node('p', '', stage.available ? `保存的结果：${stage.verdict || '不可用'} · 完成测量 mask ${stage.completedMeasurements} · 警告 ${qualityIssues(stage.warnings)} · 失败 ${qualityIssues(stage.failures)}` : '该阶段不可用；不显示零占位值作为实测结果。'));
  const list = node('ul');
  for (const [label, metric, unit] of [['Sample peak', stage.samplePeakDbfs, ' dBFS'], ['True peak', stage.truePeakDbtp, ' dBTP'], ['RMS', stage.rms, ''], ['DC', stage.dc, ''], ['响度', stage.lufs, ' LUFS']] as const) list.append(node('li', '', `${label}：${qualityMetricText(metric, unit)}`));
  const loop = stage.loop;
  list.append(node('li', '', loop.state === 'measured' ? `Loop：${loop.start}–${loop.end} · seam excess ${loop.seamExcess} · slope excess ${loop.slopeExcess} · DC difference ${loop.dcDifference}` : `Loop：${qualityMetricText({ state: loop.state, value: null })}`));
  section.append(list); return section;
}
function showBuildQuality(report: BuildQualityReview): void {
  const host = element('build-quality-report'); host.replaceChildren();
  const route = session!.artifact!.routeAudition!;
  host.append(node('p', '', `Bank generation ${report.bankGeneration} · 保存源 generation ${report.sourceGeneration} · Profile ${report.profileId} · bank ${report.bankBytes} bytes · ${report.summary.sources} 音源（已分配 ${report.summary.assignedSources} / 未分配 ${report.summary.unassignedSources}）`));
  host.append(node('p', '', `保存的默认路线：${(session!.draft as DraftV3).route.state_ids.join(' → ')}；Build ${route.mode === 'custom' ? '临时自定义' : '默认'}路线：${route.stateIds.join(' → ')}。不替换项目默认路线。`));
  host.append(node('p', 'muted tiny', `预算（原生字段）：${Object.entries(report.profileBudget).map(([key, value]) => `${key}: ${value}`).join(' · ') || '不可用'}。storage_decisions：不可用，未推断强制流式。`));
  host.append(node('p', report.summary.warningStages || report.summary.failureStages ? 'quality-warning' : '', `警告阶段 ${report.summary.warningStages} · 失败阶段 ${report.summary.failureStages} · 不可用阶段 ${report.summary.unavailableStages}。这些结果仅供审阅，不会自动修改配器或媒体。`));
  const codecs = new Map<string, number>();
  for (const sound of report.sounds) codecs.set(sound.codec.kind, (codecs.get(sound.codec.kind) || 0) + 1);
  host.append(node('p', '', `Codec：${[...codecs].map(([kind, count]) => `${kind} × ${count}`).join(' · ')}；Resident ${report.sounds.filter(s => s.storage === 'resident').length} / Streaming ${report.sounds.filter(s => s.storage === 'streaming').length}`));
  for (const sound of report.sounds) {
    const card = node('details', 'quality-source');
    card.append(node('summary', '', `${sound.soundId} · ${sound.relativePath} · ${sound.storage} · ${sound.codec.kind} · ${sound.assignments.length ? `${sound.assignments.length} 处配器` : '未分配音源'} · 警告 ${qualityIssues(sound.normalized.warnings | sound.encoded.warnings)} / 失败 ${qualityIssues(sound.normalized.failures | sound.encoded.failures)}`));
    card.append(node('p', '', `原始 source quality：未报告（normalized 不是原始源测量）· 来源 ${sound.sourceBytes} bytes · ${sound.frames} frames / ${sound.channels} ch · 媒体 ${sound.blobBytes} bytes · chunks ${sound.chunkCount} / seek entries ${sound.seekEntryCount} · codec v${sound.codec.version} / pre-skip ${sound.codec.preSkip} / end-trim ${sound.codec.endTrim}`));
    const provenance = sound.import;
    card.append(node('p', '', provenance.available ? `SRC：${provenance.sourceSampleRate} → ${provenance.targetSampleRate} Hz · algorithm ${provenance.srcAlgorithm} / v${provenance.srcVersion} · bypass ${provenance.bypass} · ${provenance.verdict}` : 'SRC：保存的导入来源不可用。'));
    const assignments = node('ul');
    for (const assignment of sound.assignments) assignments.append(node('li', '', `状态 ${assignment.stateName} [${assignment.stateId}] · 轨道 ${assignment.layerName} [${assignment.layerId}] · segment ${assignment.segmentId} · gain ${assignment.gainDb} dB`));
    if (!sound.assignments.length) assignments.append(node('li', '', '未在当前保存的状态/轨道中分配；仍包含在此 bank 审阅。'));
    card.append(assignments);
    const stages = node('div', 'quality-stages'); stages.append(qualityStage(sound.normalized, 'Normalized · 编码前'), qualityStage(sound.encoded, 'Encoded · 解码后')); card.append(stages);
    const hashes = node('details'); hashes.append(node('summary', '', '来源与媒体哈希'), node('p', 'muted tiny', `Source ${sound.sourceSha256} · normalized ${sound.normalizedSha256} · media ${sound.mediaSha256}`)); card.append(hashes);
    host.append(card);
  }
}
function acceptBuildQuality(result: OperationSnapshot, operation: Pending): void {
  const binding = qualityBindings.get(operation), report = result.buildQuality;
  if (!binding || binding !== qualityBinding() || buildQualityProblem() || !connected || operation.cancelRequested || result.cancelRequested !== false || result.cancellable !== false || result.status !== 'succeeded' || result.phase !== 'complete' || result.receiptStatus !== 'persisted') return;
  if (!isBuildQualityReview(report) || !session || session.draft.schema !== 'bugu.sme.web-draft/v3' || !session.artifact
    || report.sessionId !== session.id || report.revision !== session.revision || report.sourceSha256 !== session.draft.draft_sha256
    || (session.draft.constant_tempo===undefined?report.constantTempo!==undefined:!sameConstantTempo(report.constantTempo,session.draft.constant_tempo))
    || report.policySha256 !== session.draft.policy_sha256 || report.authoritySha256 !== session.draft.authority_sha256
    || report.sourceGeneration !== session.generation || report.artifactId !== session.artifact.id || report.artifactSha256 !== session.artifact.sha256
    || report.routeBindingSha256 !== session.artifact.routeAudition?.routeBindingSha256) {
    setNotice('构建质量结果结构或 Build 身份不匹配，未显示或提供下载。请重新检查当前 Build。', 'error'); return;
  }
  const actual = report.sounds.flatMap(sound => sound.assignments.map(a => [sound.soundId, a.stateId, a.stateName, a.segmentId, a.layerId, a.layerName, a.gainDb]));
  const expected = session.draft.states.flatMap(state => state.layers.map(layer => [layer.sound_id, state.id, state.name, state.segment_id, layer.id, layer.name, layer.gain_db]));
  if (JSON.stringify(actual.map(a => JSON.stringify(a)).sort()) !== JSON.stringify(expected.map(a => JSON.stringify(a)).sort())) {
    setNotice('质量报告中的配器与当前保存状态不一致，未显示或提供下载。', 'error'); return;
  }
  qualityReport = report; qualityReadyBinding = binding; showBuildQuality(report);
}

let timelineEpoch = 0;
const timelineBindings = new WeakMap<Pending, string>();
// Bookkeeping may refresh an unchanged owner after dismissal; it never authorizes a view.
const timelineRefreshBindings = new WeakMap<Pending, string>();
let timelineAdmissionBinding: string | null = null;
let timelineReport: RuntimeTimelineReview | null = null;
let timelineReadyBinding = '';
let timelineJsonUrl: string | null = null;
let timelineView: RuntimeTimelineView | null = null;
let timelineAudioRequest: AbortController | null = null;
let timelineGraphSelection: { state: string | null; edge: string | null } | null = null;
function runtimeTimelineAuthorityBinding(): string {
  return JSON.stringify([sessionEpoch, draftDocumentIdentity(session), session?.artifact, routeAudition.fingerprint()]);
}
function runtimeTimelineBinding(): string {
  return session ? JSON.stringify([timelineEpoch, sessionEpoch, session.id, session.revision, session.saved, session.actionCount, session.generation, session.draft, session.artifact, routeAudition.fingerprint()]) : '';
}
function invalidateRuntimeTimeline(): void {
  timelineEpoch++;
  timelineAdmissionBinding = null;
  if (pending?.kind === 'inspect-runtime') timelineBindings.delete(pending);
  timelineReport = null; timelineReadyBinding = '';
  if (timelineGraphSelection && canvasStateId === timelineGraphSelection.state && canvasEdgeId === timelineGraphSelection.edge) { canvasStateId = null; canvasEdgeId = null; }
  timelineGraphSelection = null;
  timelineView?.destroy(); timelineView = null;
  if (timelineJsonUrl) URL.revokeObjectURL(timelineJsonUrl);
  timelineJsonUrl = null;
  element('runtime-timeline-report').replaceChildren();
  element('runtime-timeline-seek-status').textContent = '';
  if (timelineAudioRequest && timelineAudioRequest === audioRequest) invalidateAudio(true);
  timelineAudioRequest = null;
}
function runtimeTimelineProblem(): string | null {
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  if (bootstrap?.capabilities.runtimeTimelineV1 !== true) return '本机未启用已保存 Build 执行时间线。';
  if (!session) return '请先打开项目。';
  const draft = session.draft;
  if (draft.schema !== 'bugu.sme.web-draft/v3' || draft.stinger_overlay || draft.fixed_sidechain) return '仅支持普通与出口 Cue V3；组合与旧版项目不可用。';
  if (!session.saved || session.actionCount !== 0 || draft.dirty || draft.source_dirty || draft.history_dirty) return '请先另存当前版本，再构建试听。';
  const artifact = session.artifact;
  if (artifact?.draftAudition || artifact?.overlay || artifact?.sidechain) return '草稿试听与组合产物不可检查，请使用已保存版本的普通 Build。';
  if (!artifact?.routeAudition || !artifactMatchesSelection(artifact)) return '请先为当前已保存版本与所选路线构建试听。';
  return null;
}
function runtimeTimelineCurrent(report: RuntimeTimelineReview, binding: string): boolean {
  return Boolean(connected && !recoveryUnavailable && session && report === timelineReport && binding === timelineReadyBinding && binding === runtimeTimelineBinding() && !runtimeTimelineProblem() && runtimeTimelineMatchesSession(report, session));
}
function runtimeTimelineAudioCurrent(report: RuntimeTimelineReview, binding: string): boolean {
  return Boolean(runtimeTimelineCurrent(report, binding) && isAudioCurrent() && !audioLoading && !audioError && audioUrl && ui.audio.getAttribute('src') === audioUrl
    && renderedArtifact && JSON.stringify(renderedArtifact) === JSON.stringify(session!.artifact) && runtimeTimelineMatchesSession(report, session!, renderedArtifact));
}
function renderRuntimeTimeline(): void {
  const binding = runtimeTimelineBinding(), problem = runtimeTimelineProblem();
  const waiting = pending?.kind === 'inspect-runtime' ? timelineBindings.get(pending) : null;
  if ((timelineReadyBinding && timelineReadyBinding !== binding) || (waiting && waiting !== binding) || (timelineAdmissionBinding && timelineAdmissionBinding !== binding)
    || ((!connected || recoveryUnavailable || problem) && (timelineReport || waiting))) invalidateRuntimeTimeline();
  const current = Boolean(timelineReport && runtimeTimelineCurrent(timelineReport, timelineReadyBinding));
  const audio = Boolean(current && runtimeTimelineAudioCurrent(timelineReport!, timelineReadyBinding));
  const blocked = isBusy() || !connected;
  element<HTMLButtonElement>('inspect-runtime').disabled = Boolean(problem) || blocked;
  element<HTMLButtonElement>('dismiss-runtime-timeline').disabled = !timelineReport && !timelineAdmissionBinding && !(pending?.kind === 'inspect-runtime' && timelineBindings.has(pending));
  for (const id of ['download-runtime-timeline', 'load-runtime-wav', 'download-runtime-wav']) element(id).hidden = !current;
  element<HTMLButtonElement>('download-runtime-timeline').disabled = !current || blocked;
  element<HTMLButtonElement>('load-runtime-wav').disabled = !current || blocked || audioLoading || audio;
  element<HTMLButtonElement>('download-runtime-wav').disabled = !audio || blocked;
  element('runtime-timeline-report').hidden = !current;
  timelineView?.update({ disabled: !current || blocked, canSeek: audio && Number.isFinite(ui.audio.duration) && ui.audio.duration > 0 });
  element('runtime-timeline-status').textContent = !connected || recoveryUnavailable ? '服务连接或身份尚未确认，旧时间线已失效。' : problem || (current
    ? `已核对当前 Build 与保存的运行观察。${audio ? '匹配 WAV 已载入并核验；选择事件后可显式暂停并近似定位。' : audioLoading ? '正在核验明确选择的匹配 WAV…' : '尚无已载入的匹配 WAV；可显式载入并核验。'} JSON 与 WAV 仅在点击下载时保存。`
    : waiting || timelineAdmissionBinding ? '正在检查保存的运行报告，不重新 Build。可取消操作或关闭时间线；关闭后晚到结果不会重新显示。' : '当前已保存 Build 可检查。失败、取消、待确认或未持久化的结果不会显示。');
}
function acceptRuntimeTimeline(result: OperationSnapshot, operation: Pending): void {
  const binding = timelineBindings.get(operation), report = result.runtimeTimeline;
  if (!binding || binding !== runtimeTimelineBinding() || runtimeTimelineProblem() || !connected || recoveryUnavailable || operation.cancelRequested
    || result.cancelRequested !== false || result.cancellable !== false || result.status !== 'succeeded' || result.phase !== 'complete' || result.receiptStatus !== 'persisted'
    || result.admission?.poisoned || result.admission?.activeOperationId) return;
  if (!session || !isRuntimeTimelineReview(report) || !runtimeTimelineMatchesSession(report, session)) {
    setNotice('执行时间线结构或 Build 身份不匹配，未显示或提供下载。请重新检查当前 Build。', 'error'); return;
  }
  timelineReport = report; timelineReadyBinding = binding;
  timelineView?.destroy();
  timelineView = createRuntimeTimelineView(element('runtime-timeline-report'), report, { disabled: true, canSeek: false }, {
    seek(frame) {
      if (!runtimeTimelineAudioCurrent(report, binding) || isBusy() || !Number.isFinite(ui.audio.duration) || ui.audio.duration <= 0 || !Number.isSafeInteger(frame) || frame < 0 || frame > report.renderedFrames) return;
      // No queued metadata callback and no play(): a late event cannot revive a seek.
      ui.audio.pause(); mediaCatalog?.stopPlayback();
      if (!runtimeTimelineAudioCurrent(report, binding) || isBusy()) return;
      const seconds = Math.max(0, Math.min(frame / report.sampleRate, report.renderedFrames / report.sampleRate, ui.audio.duration));
      try { ui.audio.currentTime = seconds; element('runtime-timeline-seek-status').textContent = `已暂停并请求近似定位至 ${seconds.toFixed(6)} s（报告 ${frame} frames）；HTML 媒体定位不是采样级精准跳转，播放需另行点击。`; }
      catch { element('runtime-timeline-seek-status').textContent = '浏览器尚不能定位此 WAV；请等待媒体就绪后重试。未自动播放。'; }
      renderAudio();
    },
    focusGraph(selection) {
      if (!runtimeTimelineCurrent(report, binding) || isBusy() || selection.kind === 'stop') return;
      canvasStateId = selection.kind === 'state' ? report.occurrences[selection.occurrence]?.stateId || null : null;
      canvasEdgeId = selection.kind === 'transition' ? report.transitions[selection.occurrence]?.edgeId || null : null;
      timelineGraphSelection = { state: canvasStateId, edge: canvasEdgeId };
      render(); element('graph-canvas').scrollIntoView({ block: 'center' });
      element('runtime-timeline-seek-status').textContent = `已在图中选择${canvasStateId ? `状态 ${canvasStateId}` : `边 ${canvasEdgeId}`}。仅改变查看选择，未编辑项目。`;
    },
  });
}

function runtimeBinding(): string {
  return session ? JSON.stringify([runtimeExportEpoch, sessionEpoch, session.id, session.revision, session.draft.draft_sha256,
    session.draft.schema === 'bugu.sme.web-draft/v3' ? session.draft.policy_sha256 : '', session.artifact, routeAudition.fingerprint()]) : '';
}
function clearRuntimeExport(): void {
  runtimeExportRequest?.abort(); runtimeExportRequest = null; runtimeExportLoading = false;
  if (runtimeExportUrl) URL.revokeObjectURL(runtimeExportUrl);
  runtimeExportUrl = null; runtimeExportFilename = ''; runtimeExportSha256 = ''; runtimeExportReadyBinding = '';
}
function runtimeExportProblem(): string | null {
  if(fixedMeterSession())return '固定 6/8 首片未开放此功能；仅支持普通编排、保存重开和默认路线 Build。';
  if(session?.draft.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(session.draft)){
    if(bootstrap?.capabilities.authoredTimingRuntimeExportV1!==true)return '本机未启用 Authored Timing 运行资源包导出。';
    if(!session.saved||session.draft.dirty||session.draft.source_dirty||session.draft.history_dirty||session.actionCount!==0)return '请先另存当前版本，再构建 WAV。';
    if(!session.artifact||!artifactMatchesSelection(session.artifact))return '请先为当前保存版本构建 WAV。';
    return null;
  }
  if (!(session?.draft.schema === 'bugu.sme.web-draft/v3' && isConstantTempoStinger(session.draft)) && bootstrap?.capabilities.runtimeBundleExportV3 !== true) return '本机未启用运行资源包导出。';
  if (!session) return '请先打开项目。';
  const draft = session.draft;
  if (draft.schema === 'bugu.sme.web-draft/v3' && usesConstantTempoStinger(draft) && (!isConstantTempoStinger(draft) || bootstrap?.capabilities.constantTempoStingerRuntimeExportV1 !== true)) return '本机未启用恒定速度 Stinger 的此项导出。';
  if (draft.schema !== 'bugu.sme.web-draft/v3' || (draft.stinger_overlay && !isConstantTempoStinger(draft)) || draft.fixed_sidechain) return '仅支持普通与出口 Cue V3 状态图；不支持 V1/V2 或组合项目。';
  if (isDraftAudio(session.artifact)) return '当前草稿试听不能导出，即使草稿未修改。请另存所需版本并使用原有构建试听，再导出运行资源包。';
  if (!session.saved || draft.dirty) return '请先另存当前版本，再构建 WAV。';
  if (!session.artifact || !artifactMatchesSelection(session.artifact)) return '请先为当前版本与所选路线构建 WAV。';
  return null;
}
function renderRuntimeExport(): void {
  if (runtimeExportReadyBinding && (runtimeExportReadyBinding !== runtimeBinding() || runtimeExportProblem())) clearRuntimeExport();
  const problem = runtimeExportProblem();
  const button = element<HTMLButtonElement>('export-runtime');
  button.disabled = Boolean(problem) || isBusy() || runtimeExportLoading || !connected;
  const combo = Boolean(session?.draft.schema === 'bugu.sme.web-draft/v3' && isConstantTempoStinger(session.draft));
  const authored=Boolean(session?.draft.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(session.draft));
  button.title=problem||(authored?'打包保存的 Authored Timing 原生资源；不修改项目。':combo ? '打包版本化恒定速度 Stinger 运行资源包；不修改项目。' : '打包固定所选路线的五文件运行资源包；不修改项目。');
  element('runtime-export-status').textContent = runtimeExportLoading ? '正在读取并核对 ZIP…' : problem || (runtimeExportUrl ? 'ZIP 已核验，点击下载保存到本机。' : authored ? '可导出：使用明确匹配的 Authored Scene 离线消费者。' : combo ? '可导出：须使用明确匹配的恒定速度 Stinger 消费工具。' : '可导出：供现有离线消费者使用的五文件运行资源包。');
  const handoff = element<HTMLTextAreaElement>('runtime-export-handoff');
  handoff.hidden = !runtimeExportUrl || Boolean(problem);
  handoff.value = runtimeExportUrl && !problem ? `交付文件：${runtimeExportFilename}\n完整 ZIP SHA-256：${runtimeExportSha256}\n请把此摘要与 ZIP 一起通过可信渠道交给接收者。兼容离线 kit 可直接检查或复现，无须手工解压：\nnode /ABS/KIT/kit.mjs inspect-handoff /ABS/EXPORT.zip ${runtimeExportSha256}\nnode /ABS/KIT/kit.mjs reproduce-handoff /ABS/EXPORT.zip ${runtimeExportSha256} /ABS/NEW-OUTPUT\n检查不运行原生程序；复现会运行 kit 内已核验的 runtime，并核对 WAV 与清理结果。请替换绝对路径；输出目录须全新且在 kit 外。仅限定 Linux 开发宿主，不代表 SDK、实机或跨机资格。` : '';
  if (combo && runtimeExportUrl && !problem) handoff.value = `交付文件：${runtimeExportFilename}\n完整 ZIP SHA-256：${runtimeExportSha256}\n版本化恒定速度 Stinger 运行资源包。请把摘要与 ZIP 一起通过可信渠道交给接收者，并使用明确匹配、已固定版本的消费工具。播放不需要源项目；包内保留原生绑定与预览证据。不适用于旧版五文件 kit 命令，也不代表 SDK、实机或跨机资格。`;
  if(authored&&runtimeExportUrl&&!problem)handoff.value=`交付文件：${runtimeExportFilename}\n完整 ZIP SHA-256：${runtimeExportSha256}\n请使用独立可信且匹配 handoff.json 工具 SHA-256 的 Authored Scene 消费者：\nsme-authored-scene-project-v1 --bundle /ABS/EXTRACTED/bundle --output-dir /ABS/NEW-OUTPUT\n保持 bundle 原样；核对预览 WAV。仅限离线执行，不代表 SDK、Live 或实机资格。`;
  const route = session?.artifact?.routeAudition;
  element('runtime-export-route').textContent = session?.draft.schema === 'bugu.sme.web-draft/v3'
    ? `保存的默认路线：${session.draft.route.state_ids.join(' → ')}。${route ? `WAV ${route.mode === 'custom' ? '临时自定义' : '默认'}路线：${route.stateIds.join(' → ')}。` : ''}临时路线仅记录在试听产物中，不替换项目默认路线。` : '';
  element<HTMLButtonElement>('dismiss-runtime').disabled = !runtimeExportUrl && !runtimeExportLoading && pending?.kind !== 'runtime-export';
  const download = element<HTMLButtonElement>('download-runtime');
  download.hidden = !runtimeExportUrl; download.disabled = !runtimeExportUrl || isBusy() || Boolean(problem) || !connected;
}
async function loadRuntimeExport(artifact: RuntimeExport, binding: string): Promise<void> {
  if (binding !== runtimeBinding() || runtimeExportProblem() || pending !== null) return;
  clearRuntimeExport(); runtimeExportReadyBinding = binding; runtimeExportLoading = true;
  const controller = new AbortController(); runtimeExportRequest = controller; render();
  const owned = (): boolean => runtimeExportRequest === controller && !controller.signal.aborted && binding === runtimeBinding() && !runtimeExportProblem();
  try {
    const draft = session!.draft;
    const combo = draft.schema === 'bugu.sme.web-draft/v3' && isConstantTempoStinger(draft);
    const authored=draft.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(draft);
    if (artifact.schema !== (authored?'bugu.sme.authored-runtime-export/v1':combo ? 'bugu.sme.constant-tempo-stinger-runtime-export/v1' : 'bugu.sme.runtime-export/v1') || !/^[a-f0-9]{64}$/.test(artifact.bundleSha256)
      || !/^[a-f0-9]{64}$/.test(artifact.routeBindingSha256) || artifact.routeBindingSha256 !== (authored?draft.script_sha256:combo ? draft.route_binding_sha256 : session!.artifact!.routeAudition?.routeBindingSha256)
      || artifact.url !== `/api/runtime-exports/${encodeURIComponent(artifact.id)}` || artifact.mediaType !== 'application/zip' || !Number.isSafeInteger(artifact.bytes) || artifact.bytes <= 0 || artifact.bytes > 24 * 1024 * 1024
      || !/^[a-f0-9]{64}$/.test(artifact.sha256) || !/^[A-Za-z0-9][A-Za-z0-9._ -]{0,119}\.zip$/.test(artifact.filename)
      || artifact.revision !== session!.revision || artifact.sourceSha256 !== session!.draft.draft_sha256 || artifact.artifactId !== session!.artifact!.id) throw new Error('ZIP 记录与当前项目不一致或超出下载上限。');
    const response = await fetch(`/api/runtime-exports/${encodeURIComponent(artifact.id)}`, { mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: { 'X-Bugu-Token': token }, signal: controller.signal });
    if (!response.ok) throw new Error(`无法读取 ZIP（${response.status}）。`);
    const length = response.headers.get('Content-Length'), encoding = response.headers.get('Content-Encoding');
    if (response.headers.get('Content-Type') !== 'application/zip' || !length || !/^[1-9][0-9]*$/.test(length) || Number(length) !== artifact.bytes
      || (encoding !== null && encoding.toLowerCase() !== 'identity') || response.headers.get('Transfer-Encoding') !== null) throw new Error('ZIP 响应长度或编码与导出记录不一致。');
    if (!response.body) throw new Error('ZIP 响应缺少可校验的数据流。');
    const reader = response.body.getReader();
    const data = new Uint8Array(artifact.bytes);
    let received = 0;
    try {
      while (true) {
        const { done, value } = await reader.read();
        if (!owned()) { await reader.cancel(); return; }
        if (done) break;
        if (value.byteLength > artifact.bytes - received) throw new Error('ZIP 数据超出导出记录长度。');
        data.set(value, received); received += value.byteLength;
      }
      if (received !== artifact.bytes) throw new Error('ZIP 长度与导出记录不一致。');
    } catch (error) { await reader.cancel().catch(() => {}); throw error; }
    finally { reader.releaseLock(); }
    if (data.byteLength !== artifact.bytes) throw new Error('ZIP 长度与导出记录不一致。');
    const digest = [...new Uint8Array(await crypto.subtle.digest('SHA-256', data))].map(value => value.toString(16).padStart(2, '0')).join('');
    if (digest !== artifact.sha256) throw new Error('ZIP 哈希与导出记录不一致。');
    if (!owned()) return;
    runtimeExportUrl = URL.createObjectURL(new Blob([data], { type: 'application/zip' })); runtimeExportFilename = artifact.filename; runtimeExportSha256 = artifact.sha256;
    setNotice('运行资源 ZIP 已核验。点击“下载运行资源 ZIP”保存，供现有离线消费者使用。');
  } catch (error) {
    if (!owned()) return;
    controller.abort(); setNotice(`运行资源包下载准备失败：${errorText(error)}`, 'error'); log(errorText(error), 'runtime_export_download_failed', 'error');
  } finally { if (runtimeExportRequest === controller) { runtimeExportRequest = null; runtimeExportLoading = false; } render(); }
}

function updateRouteAudition(): void {
  if (routeAudition.update({ session, enabled: !(session?.draft.schema==='bugu.sme.web-draft/v3'&&isAuthoredTiming(session.draft)) && !fixedMeterSession() && bootstrap?.capabilities.graphRouteBuildV3 === true, disabled: isBusy(false) || !connected || createOpening || ui.confirm.open || ui.saveDialog.open || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.createDialog.open })) invalidateAudio(true);
}
function artifactMatchesSelection(artifact: Artifact): boolean {
  return Boolean(session && session.artifact && artifact.revision === session.revision && session.artifact.id === artifact.id && draftArtifactMatches(artifact) && routeAudition.matches(session.artifact) && routeAudition.matches(artifact));
}

function readStorage(key: string): string | null {
  try { return sessionStorage.getItem(key); } catch { return null; }
}
function store(key: string, value: string | null): void {
  try { if (value === null) sessionStorage.removeItem(key); else sessionStorage.setItem(key, value); } catch { /* Editing still works when browser storage is unavailable. */ }
}
const fragmentToken = new URLSearchParams(window.location.hash.slice(1)).get('token');
const token = fragmentToken || readStorage(STORAGE.token) || '';
if (fragmentToken) {
  store(STORAGE.token, fragmentToken);
  history.replaceState(history.state, '', window.location.pathname + window.location.search);
}

class ApiError extends Error {
  status: number;
  code: string;
  constructor(status: number, code: string, message: string) { super(message); this.name = 'ApiError'; this.status = status; this.code = code; }
}
async function api<T>(path: string, body?: Record<string, unknown>): Promise<T> {
  const response = await fetch(path, {
    method: body === undefined ? 'GET' : 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store',
    headers: { 'X-Bugu-Token': token, ...(body === undefined ? {} : { 'Content-Type': 'application/json' }) },
    ...(body === undefined ? {} : { body: JSON.stringify(body) }),
  });
  let value: unknown;
  try { value = await response.json(); } catch {
    throw new ApiError(response.status, 'invalid_response', '本地服务返回了无法识别的响应，尚不能确认操作结果。');
  }
  if (!response.ok) {
    const error = (value as { error?: { code?: string; message?: string } })?.error;
    throw new ApiError(response.status, error?.code || 'request_failed', error?.message || `本地服务拒绝了请求（${response.status}）。`);
  }
  connected = true;
  return value as T;
}
function requestId(): string { return crypto.randomUUID(); }
function errorText(error: unknown): string { return error instanceof Error ? error.message : String(error); }
function isUncertain(error: unknown): boolean {
  return !(error instanceof ApiError) || error.code === 'invalid_response' || error.status >= 500;
}
function isDirty(): boolean { return Boolean(session?.draft.dirty); }
function draftDownloadBusy(): boolean { return Boolean(audioRequest && isDraftAudio(renderedArtifact)); }
function isBusy(includeDraftDownload = true): boolean { return replacePreparing || attachPreparing || mediaPreparing || polling || submitting !== null || (includeDraftDownload && draftDownloadBusy()) || Boolean(wavPreparation?.busy()) || stemPreparing || importPreparing || anyLiveActive() || loading || pending !== null || Boolean(session?.locked); }
function isAudioCurrent(): boolean {
  return Boolean(renderedArtifact && audioUrl && artifactMatchesSelection(renderedArtifact));
}
function currentSelections(): Selection[] {
  if (!session || session.draft.schema === 'bugu.sme.web-draft/v3') return [];
  const result: Selection[] = [];
  for (const id of selected) {
    for (const scene of session.draft.scenes) {
      const layer = scene.layers.find(candidate => candidate.id === id);
      if (layer) result.push({ sceneId: scene.id, sceneName: scene.name, layer });
    }
  }
  return result;
}
function setNotice(message: string, tone: NoticeTone = 'success', retry = false): void {
  ui.notice.className = `notice ${tone === 'success' ? '' : tone}`;
  ui.noticeText.textContent = message;
  ui.notice.hidden = false;
  ui.retry.hidden = !retry;
  element<HTMLButtonElement>('dismiss-notice').hidden = retry;
}
function log(message: string, code = 'editor', severity: LogEntry['severity'] = 'info', details?: unknown): void {
  logs.push({ message, code, severity, details, time: new Date().toLocaleTimeString([], { hour: '2-digit', minute: '2-digit', second: '2-digit' }) });
  if (logs.length > 50) logs = logs.slice(-50);
  renderDiagnostics();
}
function renderDiagnostics(): void {
  const list = element('diagnostics');
  list.replaceChildren();
  element('diagnostic-count').textContent = String(logs.length);
  if (logs.length === 0) { list.append(node('p', 'diagnostics-empty', '项目、验证与构建结果会显示在这里。')); return; }
  for (const item of logs.slice().reverse()) {
    const row = node('div', `diagnostic ${item.severity}`);
    row.append(node('span', 'diagnostic-dot'));
    const content = node('div');
    content.append(node('p', '', item.message.slice(0, 4000)), node('small', 'mono', `${item.time} · ${item.code}`));
    if (item.details !== undefined) {
      const details = node('details');
      let text: string;
      try { text = typeof item.details === 'string' ? item.details : JSON.stringify(item.details, null, 2); } catch { text = String(item.details); }
      details.append(node('summary', '', '查看诊断详情'), node('pre', '', text.slice(0, 14000)));
      content.append(details);
    }
    row.append(content); list.append(row);
  }
}
// The server is authoritative; browser storage is only a pointer to a session.
// This panel cannot dismiss a warning, clear engine custody or retry a save.
async function refreshRecovery(): Promise<void> {
  try {
    const next = await api<RecoverySnapshot>('/api/recovery');
    if ((recovery?.instanceId && next.instanceId !== recovery.instanceId) || (live.identity && next.instanceId !== live.identity.instanceId) || (graphLive?.identity && next.instanceId !== graphLive.identity.instanceId)) {
      stopAllLive(); mediaPreparedFile = null; sessionEpoch++; draftAudioBinding = null; routeAudition.reset(); invalidateAudio(true);
    }
    recovery = next; recoveryUnavailable = false;
  }
  catch (error) { stopAllLive(); recoveryUnavailable = true; draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); log(errorText(error), 'recovery_unavailable', 'warning'); }
  renderRecovery();
}
function renderRecovery(): void {
  const panel = element('recovery-panel');
  panel.replaceChildren();
  panel.hidden = !recoveryUnavailable && !recovery?.diskRecovery && !recovery?.warnings.length && !recovery?.active && !recovery?.sessions.some(value => value.id !== session?.id);
  if (panel.hidden) return;
  panel.append(node('h2', '', '恢复与待核对操作'));
  panel.append(node('p', 'muted', '当前服务保留的工作副本包括此前离开的副本。跨服务恢复仅限下方明确列出的旧目录候选，不会自动继续旧操作。'));
  if (recovery?.diskRecovery) {
    panel.append(node('h3', '', '上次服务的已保留状态'));
    panel.append(node('p', 'muted', '仅从启动时明确登记的旧工作目录恢复。恢复会重新核对源文件与编辑计划，不重试旧操作、不自动发布，也不沿用旧凭据或音频产物。'));
    const prior = recovery.diskRecovery;
    for (const issue of prior.issues) panel.append(node('p', 'notice warning', `旧状态需要核对：${issue.code}${issue.operationId ? ` · 操作 ${issue.operationId}` : ''}。保留旧目录与日志，不要重复另存或创建。`));
    if (!prior.candidates.length) panel.append(node('p', 'muted', '没有可自动核验的旧工作副本；旧文件未被修改。'));
    for (const candidate of prior.candidates) {
      const button = node('button', 'button', `从上次服务恢复 ${candidate.name} · 修订 ${candidate.revision}${candidate.dirty ? ' · 未另存' : ''}`);
      button.disabled = isBusy() || candidate.blocked || prior.status === 'blocked';
      if (candidate.blocked) button.title = '旧操作或进程清理尚未确认，请先核对。';
      button.addEventListener('click', async () => {
        if (isBusy() || candidate.blocked || prior.status === 'blocked') return;
        if (!await confirmLeave('恢复旧工作副本会离开当前未另存修改，旧发布操作不会被重试。', '明确恢复旧工作副本')) return;
        if (isBusy()) return;
        await startOperation('open', '/api/recovery/restore', { candidateId: candidate.id });
      });
      panel.append(button);
    }
  }
  if (recoveryUnavailable) panel.append(node('p', 'notice warning', '恢复状态暂不可读，不能据此认定没有异常操作。请保留工作目录，连接恢复后刷新页面。'));
  for (const warning of recovery?.warnings || []) {
    const reasons = { custody_unknown: '进程清理归属未确认，引擎保持锁定', receipt_unconfirmed: '最终回执持久化未确认', publication_unknown: '发布结果未知，不能假定未保存', publication_retained: '已观察到发布，后续核验未完成，未回滚' };
    const box = node('div', 'notice warning');
    const content = node('div');
    content.append(node('p', '', `${OP_NAMES[warning.kind]}：${warning.reasons.map(reason => reasons[reason]).join('；')}。请先核对，勿重复另存或创建。`));
    content.append(node('small', 'mono', `操作 ${warning.operationId}`));
    if (warning.outputRelativePath) content.append(node('p', '', `输出（相对工作目录）：${warning.outputRelativePath}`));
    if (warning.receiptRelativePath) content.append(node('p', '', `发布回执（相对工作目录）：${warning.receiptRelativePath}`));
    box.append(content); panel.append(box);
  }
  if (recovery?.active && ['initial-live','graph-edge-live'].includes(recovery.active.kind) && !pending && !anyLiveActive()) {
    const operationId = recovery.active.id;
    const button = node('button', 'button', '核对实时操作关闭结果（不播放）');
    button.disabled = isBusy();
    button.addEventListener('click', async () => {
      if (isBusy()) return;
      loading = true; render();
      try {
        const result = await api<OperationSnapshot>(`/api/operations/${encodeURIComponent(operationId)}`);
        if (result.id !== operationId || !restoreLiveOperation(result)) throw new Error('实时操作身份不完整，不能恢复播放。');
        await recheckCurrentLive();
      } catch (error) { setNotice(`实时关闭结果尚未确认：${errorText(error)}`, 'warning'); }
      finally { loading = false; render(); }
    });
    panel.append(button);
  }
  if (recovery?.active && !pending && !['initial-live', 'graph-edge-live', 'prepare-wav', 'restore-preparation'].includes(recovery.active.kind)) {
    const active = recovery.active;
    const button = node('button', 'button', `重新查看正在进行的${OP_NAMES[active.kind]}`);
    button.disabled = isBusy();
    button.addEventListener('click', async () => {
      if (isBusy()) return;
      if (!await confirmLeave('重新查看操作结果可能切换到该操作所属的工作副本。当前未另存修改仍保留在服务中。', '继续查看结果')) return;
      if (isBusy()) return;
      routeAudition.reset(); invalidateAudio(true);
      pending = { kind: active.kind, requestId: '', path: '', body: {}, operationId: active.id, phase: active.phase, cancellable: false, cancelRequested: false, uncertain: false };
      timelineRefreshBindings.set(pending, runtimeTimelineAuthorityBinding());
      savePending(); render(); void pollPending();
    });
    panel.append(button);
  }
  for (const retained of recovery?.sessions || []) {
    if (retained.id === session?.id) continue;
    const button = node('button', 'button', `恢复 ${retained.projectName} · 修订 ${retained.revision}${retained.dirty ? ' · 未另存' : ''}`);
    button.disabled = isBusy();
    button.addEventListener('click', async () => {
      if (isBusy() || !await confirmLeave('恢复另一份工作副本会离开当前未另存的修改。', '继续恢复')) return;
      // Modal confirmation is asynchronous: recheck before changing ownership.
      if (isBusy()) return;
      loading = true; render();
      try {
        const restored = await api<SessionSnapshot>(`/api/sessions/${encodeURIComponent(retained.id)}`);
        routeAudition.reset(); invalidateAudio(true); setSession(restored);
        setNotice('已恢复服务保留的工作副本，未重新提交编辑或发布。');
        if (session?.locked && session.operationId) {
          pending = { kind: 'command', requestId: '', path: '', body: {}, operationId: session.operationId, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false };
          savePending();
        }
      } catch (error) { setNotice(`无法恢复工作副本：${errorText(error)}`, 'error'); }
      finally { loading = false; render(); }
      if (pending?.operationId) { timelineRefreshBindings.set(pending, runtimeTimelineAuthorityBinding()); await pollPending(); }
      else if (!anyLiveActive() && session?.artifact && !isDraftAudio(session.artifact)) await loadAudio(session.artifact);
    });
    panel.append(button);
  }
}
function savePending(): void { store(STORAGE.pending, pending ? JSON.stringify(pending) : null); }
function resetIdleLiveStatus(message: string): void {
  // Only idle presentation belongs to the selected project. A retained Live
  // owner still owns its closing/unknown feedback even after project dismissal.
  if (!anyLiveActive()) element('live-status').textContent = message;
}
function setSession(next: SessionSnapshot): void {
  const graphOwner=graphLive?.identity;if(graphOwner&&(graphOwner.sessionId!==next.id||graphOwner.revision!==next.revision||graphOwner.artifactId!==next.artifact?.id))graphLive?.stop();
  const changed = draftDocumentIdentity(session) !== draftDocumentIdentity(next);
  if (changed) {
    draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); clearPortableExport(); clearRuntimeExport(); invalidateBuildQuality(); invalidateRuntimeTimeline();
    mediaPreparedFile = null; invalidateMediaSelection(); invalidateReplaceSelection(); if (replaceDialog.open) dismissReplace(); invalidateAttachSelection(); if (attachDialog.open) dismissAttach(); sessionEpoch++; if (session && (live.identity?.sessionId === session.id || graphLive?.identity?.sessionId === session.id)) stopAllLive();
    resetIdleLiveStatus('实时输出已停止。当前项目尚未开始实时播放。');
  }
  const membershipFocus = (document.activeElement as HTMLElement | null)?.dataset?.membershipFocus;
  session = next;
  updateRouteAudition();
  store(STORAGE.session, next.id);
  if (changed) { selected = []; clearGraphSoundSwap?.(); }
  if (renderedArtifact && !artifactMatchesSelection(renderedArtifact)) invalidateAudio(false);
  if (changed || initialStateFormInvalidated) {
    renderScenes();
    if (membershipFocus) document.getElementById(membershipFocus)?.focus?.();
  }
  render();
}
function render(): void {
  renderAuthoredTable();
  element('authored-init-panel').hidden=bootstrap?.capabilities.authoredTimingInitV1!==true;
  element<HTMLButtonElement>('authored-init-submit').disabled=isBusy()||authoredInitReading||!connected||!recovery?.instanceId;
  element<HTMLButtonElement>('authored-init-read').disabled=isBusy()||authoredInitReading||!connected||!recovery?.instanceId;
  // Missing optional capability leaves the separate entry disabled. Its state
  // and recovery never enter the existing project Pending/session workflow.
  if (!wavPreparation && bootstrap?.capabilities.wavPreparationV1 === true) {
    wavPreparation = mountWavPreparation({
      context: () => ({ token, capable: bootstrap?.capabilities.wavPreparationV1 === true, connected,
        instanceId: recoveryUnavailable ? null : recovery?.instanceId || null, sessionEpoch,
        busy: replacePreparing || attachPreparing || mediaPreparing || polling || submitting !== null || draftDownloadBusy() || stemPreparing || importPreparing || anyLiveActive() || loading || pending !== null || Boolean(session?.locked),
        active: recovery?.active || null, catalog: recovery?.diskRecovery }),
      captureHandoff: capturePreparedHandoff,
      changed: () => render(), refresh: () => refreshRecovery(),
    });
  }
  wavPreparation?.update();
  if (!wavPreparation) element<HTMLButtonElement>('open-wav-preparation').disabled = true;
  updateRouteAudition();
  renderRecovery();
  const busy = isBusy() || anyLiveActive();
  renderGraphLive(busy);
  const maxActions = session?.maxActions ?? bootstrap?.capabilities.maxActions ?? 15;
  const atLimit = Boolean(session && session.actionCount >= maxActions);
  const generationLimit = Boolean(session && session.generation >= (bootstrap?.capabilities.maxGenerations ?? 8));
  const catalogModel = { session, token, canAudition: bootstrap?.capabilities.sourceAuditionV1 === true, canStingerCatalog: bootstrap?.capabilities.constantTempoStingerMediaCatalogV1 === true, canStingerAudition: bootstrap?.capabilities.constantTempoStingerSourceAuditionV1 === true, onBeforePlayback: () => { ui.audio.pause(); stopAllLive(); }, disabled: busy || !connected || fixedMeterSession() || (session?.draft.schema === 'bugu.sme.web-draft/v3' && isConstantTempoStinger(session.draft) ? bootstrap?.capabilities.constantTempoStingerMediaCatalogV1 !== true : bootstrap?.capabilities.mediaCatalogV3 !== true) };
  if (mediaCatalog) mediaCatalog.update(catalogModel); else mediaCatalog = mountMediaCatalog(element('media-catalog'), catalogModel);
  const waveformModel = { session, token, disabled: busy || !connected || fixedMeterSession() || bootstrap?.capabilities.sourceWaveform !== true,
    exitCueEditable: !atLimit && !generationLimit && bootstrap?.capabilities.explicitGraphV3 === true && bootstrap.capabilities.exitCueTimingV3 === true,
    applyExitCue: applyWaveformExitCue };
  if (sourceWaveform) sourceWaveform.update(waveformModel); else sourceWaveform = mountSourceWaveform(element('source-waveform'), waveformModel);
  livePlay.disabled = busy || !connected || recoveryUnavailable || !recovery?.instanceId || !bootstrap?.capabilities.initialLive || !session?.artifact || isDraftAudio(session.artifact) || session.draft.dirty || session.draft.schema !== 'bugu.sme.web-draft/v1';
  liveStop.disabled = !live.canStop;
  liveRecheck.hidden = !anyLiveActive(); liveRecheck.disabled = !live.canRecheck;
  element('live-availability').textContent = session?.draft.schema === 'bugu.sme.web-draft/v3'
    ? 'V3 完整状态图实时播放尚未实现；下方单转场预览仅支持受限普通 V3，此处仍是原始 V1 初始状态桥。普通与出口 Cue V3 可使用「试听当前草稿」生成离线 WAV，不会自动播放。'
    : !bootstrap?.capabilities.initialLive ? '本机未启用 V1 原生实时桥；实时播放不可用。已有离线构建试听不受影响。'
    : '仅已保存并构建的原始 V1 初始状态，输出到当前浏览器，最多 120 秒，不支持状态切换。停止先静音，确认持久回执与原生清理后才解锁。';
  const choices = currentSelections();
  const draft = session?.draft;
  const graph = draft?.schema === 'bugu.sme.web-draft/v3' ? draft : null;
  for (const id of ['media-update-project', 'media-update-status']) element(id).hidden = Boolean(graph?.constant_tempo && !graph.constant_tempo_media_update);
  element('live-controls').hidden = Boolean(graph?.constant_tempo||graph&&usesFixedMeter(graph));
  ui.connection.textContent = connected ? '本地服务已连接' : token ? '等待本地服务' : '缺少访问凭证';
  ui.connection.className = `connection-status ${connected ? 'connected' : 'error'}`;
  ui.projects.disabled = !bootstrap || busy;
  ui.open.disabled = !bootstrap || !ui.projects.value || busy;
  ui.newProject.disabled = !bootstrap?.recipes.length || busy || createOpening || stemOpening || stemDialog.open;
  ui.newProject.title = bootstrap && !bootstrap.recipes.length ? '本机未注册创建配方。' : '从本机已注册配方创建独立项目，在新建窗口明确选择项目类型。';
  renderCreateControls();
  renderPortableImport();
  renderStemCreation();
  ui.close.disabled = !session || Boolean(wavPreparation?.busy()) || stemPreparing || importPreparing || loading || pending !== null || Boolean(session.locked);
  const graphEditingUnavailable = Boolean(graph && (bootstrap?.capabilities.explicitGraphV3 !== true || (usesConstantSidechain(graph) ? !canEditConstantSidechain(graph) : usesConstantTempoStinger(graph) && !canEditStinger(graph))));
  ui.undo.disabled = fixedMeterSession()&&!canArrangeGraph(session!.draft as DraftV3) || !session?.draft.can_undo || busy || atLimit || generationLimit || graphEditingUnavailable;
  ui.redo.disabled = fixedMeterSession()&&!canArrangeGraph(session!.draft as DraftV3) || !session?.draft.can_redo || busy || atLimit || generationLimit || graphEditingUnavailable;
  ui.validate.disabled = Boolean(graph && usesConstantSidechain(graph) && !canEditConstantSidechain(graph)) || fixedMeterSession()&&!canArrangeGraph(session!.draft as DraftV3) || !session || busy || generationLimit;
  ui.validate.title = generationLimit ? '已到编辑代数上限，可读取和构建现有项目，不能再运行派生验证。' : '在私有验证分支运行真实项目验证，不增加当前项目代数。';
  ui.save.disabled = Boolean(graph && usesConstantSidechain(graph) && !canEditConstantSidechain(graph)) || fixedMeterSession()&&!canArrangeGraph(session!.draft as DraftV3) || !session || busy || generationLimit;
  const sidechainIssue = sidechainAttachProblem();
  element<HTMLButtonElement>('stinger-sidechain-project').disabled = Boolean(sidechainIssue || busy || !connected || createOpening || stemOpening || sidechainDialog.open || checkpointDialog.open || attachDialog.open || replaceDialog.open || mediaDialog.open || ui.saveDialog.open || ui.createDialog.open || stemDialog.open || ui.confirm.open);
  element('stinger-sidechain-status').textContent = sidechainIssue || '添加固定音乐侧链到新副本，不上传音频、不改变原项目。';
  element<HTMLButtonElement>('stinger-sidechain-submit').disabled = busy || !connected;
  const replaceIssue = replaceProblem();
  element<HTMLButtonElement>('stinger-media-replace-project').disabled = Boolean(replaceIssue || busy || !connected || createOpening || stemOpening || replaceDialog.open || attachDialog.open || mediaDialog.open || sidechainDialog.open || checkpointDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open);
  element('stinger-media-replace-status').textContent = replaceIssue || '替换现有唯一 Stinger 音效并创建新副本，原项目和 16 个场景 WAV 不变，不自动播放。';
  element<HTMLButtonElement>('stinger-media-replace-submit').disabled = busy || !connected;
  element('stinger-media-replace-retry').hidden = pending?.kind !== 'stinger-media-replace' || Boolean(pending.operationId) || replacePayloads.has(pending);
  element<HTMLInputElement>('stinger-media-replace-retry-file').disabled = replacePreparing || polling || Boolean(submitting);
  const attachIssue = attachProblem();
  element<HTMLButtonElement>('stinger-attach-project').disabled = Boolean(attachIssue || busy || !connected || createOpening || stemOpening || replaceDialog.open || attachDialog.open || mediaDialog.open || sidechainDialog.open || checkpointDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open);
  element('stinger-attach-status').textContent = attachIssue || '向新副本添加第一个 Stinger，原项目不变；仅接受已兼容 WAV，不自动播放。';
  element<HTMLButtonElement>('stinger-attach-submit').disabled = busy || !connected;
  element('stinger-attach-retry').hidden = pending?.kind !== 'stinger-attach' || Boolean(pending.operationId) || attachPayloads.has(pending);
  element<HTMLInputElement>('stinger-attach-retry-file').disabled = attachPreparing || polling || Boolean(submitting);
  element('media-update-retry').hidden = pending?.kind !== 'media-update' || Boolean(pending.operationId) || mediaPayloads.has(pending);
  element<HTMLInputElement>('media-update-retry-file').disabled = mediaPreparing || polling || Boolean(submitting);
  const mediaIssue = mediaProblem();
  element<HTMLButtonElement>('media-update-project').disabled = Boolean(mediaIssue || busy || !connected || createOpening || stemOpening || replaceDialog.open || attachDialog.open || mediaDialog.open || sidechainDialog.open || checkpointDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open);
  element('media-update-format').textContent = graph?.constant_tempo ? `仅接受已经兼容的单声道 48 kHz PCM16、${graph.constant_tempo.loop_frames} 帧 WAV（${graph.constant_tempo.bpm} BPM 四小节）。BPM 不变，不转换、不裁剪、不补齐、不归一化；格式由原生工具验证。` : '仅接受已经兼容的单声道 48 kHz PCM16、384000 帧 WAV。这里不转换、不裁剪、不补齐、不归一化；格式由原生工具验证。';
  element('media-update-status').textContent = mediaIssue || '一次更新一个已分配 sound，保留 16 个声音身份；新副本不继承旧撤销/重做。';
  element<HTMLButtonElement>('media-update-submit').disabled = busy || !connected;
  const checkpointIssue = checkpointProblem();
  element<HTMLButtonElement>('checkpoint-project').disabled = Boolean(checkpointIssue || busy || !connected || createOpening || stemOpening || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.saveDialog.open || ui.createDialog.open || ui.confirm.open || stemDialog.open);
  element('checkpoint-status').textContent = checkpointIssue || `可在达到上限前或达到上限后创建。当前代数 ${session?.generation} / ${bootstrap?.capabilities.maxGenerations ?? 8}，本轮动作 ${session?.actionCount} / ${maxActions}。原生累计历史上限为 64；未提供精确已用总数，不推算剩余次数。新副本仍受编辑、操作与存储限制。`;
  ui.save.title = generationLimit ? '已到编辑代数上限，保留现有项目与历史，不再另存新一代。' : '另存新的可编辑分支，不覆盖原项目。';
  const needsSave = Boolean((graph || bootstrap?.capabilities.buildSavedOnly) && session && (!session.saved || (graph && isAuthoredTiming(graph)&&(graph.dirty||session.actionCount!==0)) || (graph && usesConstantTempoStinger(graph) && graph.dirty) || (graph && usesConstantSidechain(graph) && (graph.dirty || graph.source_dirty || graph.history_dirty || session.actionCount !== 0))));
  const overlay = graph?.stinger_overlay;
  const graphBuildUnavailable = Boolean(graph && (isAuthoredTiming(graph)?bootstrap?.capabilities.authoredTimingBuildV1!==true:usesFixedMeter(graph)?(!validFixedMeterDraft(graph)||bootstrap?.capabilities.fixedMeterBuildV1!==true):usesConstantSidechain(graph) ? (!isConstantSidechain(graph) || bootstrap?.capabilities.constantTempoStingerSidechainBuildV1 !== true) : graph.fixed_sidechain ? bootstrap?.capabilities.fixedSidechainBuildV1 !== true : (overlay ? !canBuildStinger(graph) : bootstrap?.capabilities.graphBuildV3 !== true)));
  ui.build.disabled = !session || busy || needsSave || graphBuildUnavailable || !routeAudition.canBuild();
  ui.build.title = graph&&isAuthoredTiming(graph)&&authoredBuffer?.changed?'此构建仅使用已保存的原生表，不包含下方尚未应用的输入。请先Apply/SaveAs以构建新表。':graph?.fixed_sidechain && graphBuildUnavailable ? '本机未启用固定侧链离线构建与运行能力。' : graphBuildUnavailable ? (overlay ? '本机未启用显式 Stinger 离线构建与运行能力。' : '本机未启用 V3 图构建能力。') : needsSave ? '请先另存当前版本，再构建试听。' : '使用真实场景构建与运行流程生成 WAV。';
  const auditionProblem = draftAuditionProblem();
  const auditionSupported = Boolean(graph && canArrangeGraph(graph) && !usesFixedMeter(graph) && !graph.stinger_overlay && !graph.fixed_sidechain) || Boolean(graph && isConstantTempoStinger(graph));
  element('draft-audition-panel').hidden = !auditionSupported;
  ui.draftAudition.disabled = Boolean(auditionProblem || busy || !connected || createOpening || ui.confirm.open || ui.saveDialog.open || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.createDialog.open || stemDialog.open);
  ui.draftAudition.title = auditionProblem || '直接用当前草稿和明确选择的临时路线生成原生离线 WAV；不保存或发布，不自动播放。';
  element('draft-audition-status').textContent = auditionProblem || '可试听当前草稿，包括仅历史改变的草稿。不会消耗编辑动作或代数；仍受正常操作数、磁盘和 WAV 大小限制。';
  ui.swap.disabled = choices.length !== 2 || choices[0]?.sceneId === choices[1]?.sceneId || busy || atLimit || generationLimit;
  ui.exchange.disabled = ui.swap.disabled;
  ui.clear.disabled = selected.length === 0 || busy;
  const gainChoice = choices.length === 1 ? choices[0] : null;
  gainForm.hidden = !gainChoice;
  const binding = gainChoice ? `${session!.id}:${session!.revision}:${gainChoice.layer.id}` : '';
  if (binding !== gainBinding) {
    gainBinding = binding;
    gainInput.value = gainChoice ? String(gainChoice.layer.gain_db) : '';
    gainInput.setCustomValidity('');
  }
  element('gain-layer-name').textContent = gainChoice ? `${gainChoice.sceneName} / ${gainChoice.layer.name}（当前 ${gainChoice.layer.gain_db} dB）` : '';
  gainInput.disabled = !gainChoice || busy || atLimit || generationLimit;
  gainApply.disabled = gainInput.disabled;

  const variable = draft?.schema === 'bugu.sme.web-draft/v2' ? draft : null;
  element('selection-panel').hidden = Boolean(graph);
  element('track-workflow').hidden = Boolean(graph);
  element('timeline-section').hidden = Boolean(graph);
  element('fixed-profile-tags').hidden = Boolean(graph);
  element('arrangement-heading').textContent = graph ? '显式场景图 · V3' : '场景配器';
  element('arrangement-description').textContent = graph&&isAuthoredTiming(graph)?`作者时间表 · 固定 4/4 · 960 PPQ · ${graph.authored_timing!.regions.length} 段 · ${graph.authored_timing!.loop_frames} 帧。整表、循环、所有出口 tick 与 fade 一次原子应用/撤销；总 PCM 长度必须不变，不隐式伸缩或裁剪。Stinger/侧链只读。`:graph&&usesFixedMeter(graph)?'固定 6/8 作者项目：120 四分音符 BPM，八分音符分组 3+3；四小节循环 288000 帧。仅普通编排、撤销重做、保存重开和默认路线 Build；能力由当前工具明确授予。不转换既有项目，不支持 Cue、Stinger 或 Live。':graph?.constant_tempo ? (canArrangeStinger(graph) ? '恒定速度 Stinger：已启用独立编排能力，支持有界图编排、增益和 Stinger 参数编辑。BPM 不变；不支持 Cue、侧链、Live、继续编辑副本或音源更新。' : canArrangeGraph(graph) ? '恒定速度项目：支持有界状态图编曲及当前草稿离线试听。BPM 创建后不可变。' : canEditStinger(graph) ? '恒定速度 Stinger：仅支持音轨增益、Stinger ID 与同步方式、撤销与重做。BPM 与结构不可变。' : '恒定速度项目：编辑须使用当前工具明确提供的能力。BPM 创建后不可变。') : graph ? '状态、边与默认路线来自真实引擎元数据。支持有界拆分、合并及边编辑；图合法性由引擎最终验证。' : '声音随场景切换。选择两张声音卡片，交换真实音源引用。';
  element('graph-panel').hidden = !graph;
  updateGraphCanvas(!graph || !(canArrangeGraph(graph) || canEditConstantSidechain(graph) || isAuthoredTiming(graph)&&bootstrap?.capabilities.authoredTimingEditV1===true) || bootstrap?.capabilities.explicitGraphV3 !== true || busy || atLimit || generationLimit);
  element('graph-edit-status').textContent = graph&&isAuthoredTiming(graph)?`作者时间表 · 固定4/4 · ${graph.authored_timing!.regions.length}段 · ${graph.authored_timing!.loop_frames}帧。仅完整时间表与布局、撤销重做；不支持拆分合并、音轨或composition编辑。未应用输入不是保存表，Build只播放保存版本。`:graph&&usesFixedMeter(graph)?(canArrangeGraph(graph)?'固定 6/8 · 3+3 · 120 四分音符 BPM · 960 PPQ · 72000 帧/小节 · 288000 帧/四小节 · 6000 帧淡化。布局、初始状态、交换及增删轨仍需各自能力。':'固定 6/8 能力缺失或字段无效；编辑未开放。'):graph?.constant_tempo ? `${graph.constant_tempo.bpm} BPM · 4/4 · 960 PPQ · ${graph.constant_tempo.loop_frames} 帧/循环 · 6000 帧淡化。${canArrangeGraph(graph) ? '可编辑结构；布局、初始状态与音轨操作仍须各自原生能力。2–8 状态、1–8 边、每状态 1–4 轨、总计最多 16 轨。' : isConstantTempoStinger(graph) && bootstrap?.capabilities.constantTempoStingerDraftAuditionV1 === true ? '结构与布局不可编辑；可试听当前草稿，交付请先另存再构建。' : '结构与布局不可编辑；试听请先另存再构建。'}` : !graph ? '' : !bootstrap?.capabilities.explicitGraphV3 ? '本机未启用 V3 图编辑能力。' : generationLimit ? '已到编辑代数上限。' : atLimit ? '编辑动作已用完，请另存后继续。' : 'V3 专用：2–8 状态、1–8 边、每状态 1–4 轨、总计最多 16 轨。拆分与合并仅移动已有音轨。';
  for (const container of ['graph-states', 'graph-edges', 'graph-structure']) for (const control of element(container).querySelectorAll<HTMLButtonElement | HTMLSelectElement | HTMLInputElement>('button,select,input')) control.disabled = control.dataset.overlayTrigger === 'true' ? busy || !overlay || (graphBuildUnavailable && !(graph && isConstantTempoStinger(graph) && bootstrap?.capabilities.constantTempoStingerDraftAuditionV1 === true)) : !graph || bootstrap?.capabilities.explicitGraphV3 !== true || (control.dataset.overlayEdit === 'true' && !canEditStinger(graph)) || busy || atLimit || generationLimit || control.dataset.structuralBlocked === 'true';
  trackPanel.hidden = !variable;
  element('profile-scope').textContent = graph&&usesFixedMeter(graph)?'固定 6/8 · 3+3 · 120 四分音符 BPM':graph?.constant_tempo ? `恒定速度 V3 · ${graph.constant_tempo.bpm} BPM（固定）` : graph ? `V3 · ${graph.states.length} 状态 · ${graph.edges.length} 边` : variable ? 'V2 · 4 场景 · 每场景 1–4 轨 · 16 音源' : 'V1 · 4 场景 · 固定 16 轨';
  const trackKey = session ? `${session.id}:${session.revision}` : '';
  if (trackKey !== trackBinding) {
    trackBinding = trackKey;
    addTrackId.value = ''; addTrackId.setCustomValidity('');
    addTrackScene.replaceChildren(); addTrackSound.replaceChildren();
    if (variable && session) {
      for (const scene of variable.scenes.filter(value => value.layers.length < 4)) {
        const option = node('option', '', `${scene.name}（${scene.layers.length}/4 轨）`); option.value = scene.id; addTrackScene.append(option);
      }
      for (const sound of variable.available_sounds || []) {
        const option = node('option', '', `${sound.name} · ${sound.id}`); option.value = sound.id; addTrackSound.append(option);
      }
    }
  }
  const removable = variable && gainChoice && variable.scenes.find(value => value.id === gainChoice.sceneId)!.layers.length > 1;
  removeTrack.hidden = !removable;
  removeTrack.disabled = !removable || busy || atLimit || generationLimit;
  const addDisabled = !variable || !addTrackScene.options.length || !addTrackSound.options.length || busy || atLimit || generationLimit;
  for (const control of [addTrackScene, addTrackSound, addTrackId, addTrack]) control.disabled = addDisabled;

  element('project-heading').textContent = session?.projectName || '让场景，拥有声音。';
  element('project-subtitle').textContent = session ? `${graph ? '显式图工作副本' : '四场景配器工作副本'} · 修订 ${session.draft.document_revision} · ${session.saved ? '已保存的当前版本' : '原项目只读'}` : '打开一个项目，开始编排四个场景中的声音。';
  element('sidebar-project-name').textContent = session?.projectName || '尚未打开项目';
  const location = element('project-location');
  location.hidden = !session?.projectLocation;
  location.textContent = session?.projectLocation ? `项目目录（相对工作目录）：${session.projectLocation}` : '';
  location.title = session?.projectLocation || '';
  element('edit-count').textContent = `${session?.actionCount ?? '—'} / ${maxActions}`;
  element('generation-count').textContent = `${session?.generation ?? '—'} / ${bootstrap?.capabilities.maxGenerations ?? 8}`;
  element('document-revision').textContent = String(session?.draft.document_revision ?? '—');
  const sha = session?.draft.base_project_sha256 || '';
  element('original-sha').textContent = sha ? `${sha.slice(0, 7)}…${sha.slice(-5)}` : '—';
  element('original-sha').title = sha;
  const validation = element('validation-status');
  const verified = Boolean(session && session.validation.revision === session.revision && session.validation.status === 'passed');
  validation.textContent = verified ? '✓ 当前版本已验证' : session?.validation.status === 'failed' ? '验证未通过' : session?.validation.status === 'cancelled' ? '验证已取消' : '当前版本未验证';
  validation.className = `validation-status ${verified ? 'verified' : ''}`;
  validation.hidden = !session;
  const dirty = element('dirty-badge');
  dirty.textContent = !session ? '未打开项目' : isDirty() ? '● 有未另存修改' : session.saved ? '无未保存修改' : '原始版本';
  dirty.className = `pill ${isDirty() ? 'warning' : session ? 'success' : 'neutral'}`;
  if (generationLimit) {
    element('selection-title').textContent = `已到 ${bootstrap?.capabilities.maxGenerations ?? 8} 代上限`;
    element('selection-description').textContent = '可读取现有项目、构建并试听；不再编辑、验证或另存新一代，原保存项目及已有历史不变。普通与出口 Cue V3 可使用「创建继续编辑副本」。';
  } else if (atLimit) {
    element('selection-title').textContent = `已用完 ${maxActions} 个编辑动作`;
    element('selection-description').textContent = '另存此版本后，打开新分支开始下一轮编辑。撤销和重做也计入动作数。';
  } else if (choices.length === 2) {
    element('selection-title').textContent = `${choices[0].sceneName} ⇄ ${choices[1].sceneName}`;
    element('selection-description').textContent = `${choices[0].layer.sound_name} ↔ ${choices[1].layer.sound_name} · 交换音源仅改变声音引用；交换整条音轨连同增益与全部属性改变场景归属，可整体撤销`;
  } else if (choices.length === 1) {
    element('selection-title').textContent = `已选 A · ${choices[0].layer.sound_name}`;
    element('selection-description').textContent = `来自「${choices[0].sceneName}」· 可在下方修改增益，或再选一个其他场景的音轨交换。`;
  } else {
    element('selection-title').textContent = '选择两个不同场景的音轨';
    element('selection-description').textContent = '点选音轨卡片，可交换音源或整条音轨归属。';
  }
  ui.opPanel.hidden = !pending && !loading && !session?.locked;
  if (pending) {
    ui.opTitle.textContent = pending.uncertain ? '连接中断，结果尚未确认' : pending.cancelRequested ? `正在取消${OP_NAMES[pending.kind]}` : `正在${OP_NAMES[pending.kind]}`;
    const phase = PHASE_NAMES[pending.phase] || '本地引擎正在处理';
    ui.opDescription.textContent = pending.uncertain ? '重新检查会使用同一请求标识，不会重复发起操作。' : (pending.kind === 'save-as' || (pending.kind === 'checkpoint' || (pending.kind === 'stinger-checkpoint' || pending.kind === 'stinger-sidechain-attach') || pending.kind === 'media-update' || pending.kind === 'stinger-attach' || pending.kind === 'stinger-media-replace')) ? `${phase}。另存为原子发布，执行中请等待结果。` : `${phase}。原项目保持只读。`;
    ui.cancelOp.hidden = !pending.cancellable || !pending.operationId || pending.uncertain;
    ui.cancelOp.disabled = pending.cancelRequested || cancelSending;
    ui.cancelOp.textContent = pending.cancelRequested ? '正在取消…' : '取消';
  } else if (loading) {
    ui.opTitle.textContent = '正在连接本地工作区'; ui.opDescription.textContent = '读取注册项目与恢复工作副本…'; ui.cancelOp.hidden = true;
  }
  else if (session?.locked) {
    ui.opTitle.textContent = '本地进程状态尚未确认';
    ui.opDescription.textContent = '此工作副本保持锁定。请保留诊断与回执，核对本地进程后再继续；不要重复提交另存。';
    ui.cancelOp.hidden = true;
  }
  for (const button of ui.grid.querySelectorAll<HTMLButtonElement>('.track-card')) {
    button.disabled = busy || atLimit || generationLimit;
    const index = selected.indexOf(button.dataset.layerId || '');
    button.classList.toggle('selected-a', index === 0); button.classList.toggle('selected-b', index === 1);
    button.setAttribute('aria-pressed', String(index !== -1));
    const indicator = button.querySelector('.track-select-indicator');
    if (indicator) indicator.textContent = index === 0 ? 'A' : index === 1 ? 'B' : '';
  }
  renderAudio();
  renderPortableExport(); renderRuntimeExport(); renderBuildQuality(); renderRuntimeTimeline();
}
let clearInitialStateForm: (() => void) | null = null;
let initialStateFormInvalidated = false;
function renderScenes(): void {
  clearInitialStateForm?.(); clearInitialStateForm = null; initialStateFormInvalidated = false;
  clearGraphSoundSwap = null;
  ui.grid.replaceChildren();
  ui.empty.hidden = Boolean(session);
  ui.grid.hidden = !session;
  const timeline = element('scene-timeline');
  timeline.replaceChildren();
  element('graph-structure').replaceChildren(); element('graph-states').replaceChildren(); element('graph-edges').replaceChildren(); element('graph-route').replaceChildren();
  if (!session) { timeline.append(node('p', 'muted tiny', '打开项目后显示场景顺序。')); return; }
  if (session.draft.schema === 'bugu.sme.web-draft/v3') { ui.grid.hidden = true; renderGraph(); return; }
  session.draft.scenes.forEach((scene, sceneIndex) => {
    const color = COLORS[sceneIndex % COLORS.length];
    const card = node('section', 'scene-card'); card.style.setProperty('--scene', color);
    const headingId = `scene-heading-${sceneIndex}`; card.setAttribute('aria-labelledby', headingId);
    const head = node('div', 'scene-header');
    head.append(node('span', 'scene-index', String(sceneIndex + 1).padStart(2, '0')));
    const title = node('div', 'scene-heading'); const name = node('h3', '', scene.name); name.id = headingId; name.title = scene.name;
    const id = node('p', '', scene.id); id.title = scene.id;
    title.append(name, id); head.append(title, node('span', 'scene-track-count', `${scene.layers.length} 轨`)); card.append(head);
    const tracks = node('div', 'track-list');
    scene.layers.forEach((layer, index) => {
      const button = node('button', 'track-card'); button.type = 'button'; button.dataset.layerId = layer.id;
      button.setAttribute('aria-label', `${scene.name}，音轨 ${index + 1}，${layer.name}，声音 ${layer.sound_name}`);
      button.setAttribute('aria-pressed', 'false'); button.title = `${layer.name}\n${layer.sound_name}\n${layer.path}`;
      const top = node('span', 'track-topline'); top.append(node('span', 'track-name', `${String(index + 1).padStart(2, '0')} / ${layer.name}`), node('span', 'track-select-indicator'));
      const sound = node('span', 'sound-name');
      const glyph = node('span', 'sound-glyph'); glyph.setAttribute('aria-hidden', 'true');
      for (let i = 0; i < 4; i++) glyph.append(node('i'));
      sound.append(glyph, document.createTextNode(layer.sound_name));
      button.append(top, sound, node('span', 'sound-id', `${layer.sound_id} · ${layer.gain_db} dB`));
      button.addEventListener('click', () => selectLayer(scene.id, layer.id)); tracks.append(button);
    });
    card.append(tracks, node('div', 'scene-footer', `${scene.layers.length} 条独立音源 · ${session!.draft.schema === 'bugu.sme.web-draft/v2' ? 'V2 有界场景' : 'V1 固定场景'}`));
    ui.grid.append(card);
    const segment = node('div', 'timeline-segment'); segment.style.setProperty('--scene', color);
    segment.append(node('small', '', String(sceneIndex + 1).padStart(2, '0')), node('span', '', scene.name)); segment.title = scene.name;
    timeline.append(segment);
  });
}
function updateGraphCanvas(disabled: boolean): void {
  const current = session;
  if (!current || current.draft.schema !== 'bugu.sme.web-draft/v3') {
    graphCanvas?.destroy(); graphCanvas = null; canvasSessionId = null; canvasStateId = null; canvasEdgeId = null; return;
  }
  if (canvasSessionId !== current.id) { graphCanvas?.destroy(); graphCanvas = null; canvasStateId = null; canvasEdgeId = null; canvasSessionId = current.id; }
  const draft = current.draft;
  if (!draft.states.some(s => s.id === canvasStateId)) canvasStateId = null;
  if (!draft.edges.some(e => e.id === canvasEdgeId)) canvasEdgeId = null;
  const positions = Object.fromEntries((draft.author_layout?.positions || []).map(p => [p.state, {x:p.x,y:p.y}]));
  const model = { draft, positions, disabled, structureEditable: canArrangeGraph(draft), layoutEditable: (canArrangeGraph(draft) || canEditConstantSidechain(draft) || isAuthoredTiming(draft)&&bootstrap?.capabilities.authoredTimingEditV1===true) && draft.author_layout !== undefined, contextKey: `${current.id}:${current.revision}`, selectedStateId: canvasStateId, selectedEdgeId: canvasEdgeId };
  if (graphCanvas) { graphCanvas.update(model); return; }
  const choose = (id: string, value: string): void => {
    const control = document.getElementById(id) as HTMLSelectElement | null;
    if (control) { control.value = value; control.dispatchEvent(new Event('change', {bubbles:true})); }
  };
  const focusForm = (id: string): void => { const control=element<HTMLSelectElement>(id); control.focus(); control.scrollIntoView({block:'center'}); };
  graphCanvas = mountGraphCanvas(element('graph-canvas'), model, {
    requestSplit(id) { choose('split-state-id',id); focusForm('split-layer-id'); },
    requestMerge(id) { choose('merge-state-id',id); focusForm('merge-state-id'); },
    requestRemoveEdge(id) { choose('remove-edge-id',id); focusForm('remove-edge-id'); },
    selectState(id) { clearGraphSoundSwap?.(); canvasStateId = id; canvasEdgeId = null; choose('split-state-id',id); choose('merge-state-id',id); },
    selectEdge(id) { clearGraphSoundSwap?.(); canvasEdgeId = id; canvasStateId = null; choose('remove-edge-id',id); },
    async moveNode(id,x,y) {
      if (!session || session.draft.schema !== 'bugu.sme.web-draft/v3' || isBusy()) return;
      const draft = session.draft;
      await sendCommand({type:'set-node-position',stateId:id,x,y,expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256});
    },
    connect(from,to) {
      if (!session || session.draft.schema !== 'bugu.sme.web-draft/v3' || isBusy()) return;
      choose('add-edge-from',from); choose('add-edge-to',to);
      const input = element<HTMLInputElement>('add-edge-id');
      if (!input.value) { let n=1; while(session.draft.edges.some(e=>e.id===`canvas-edge-${n}`)) n++; input.value=`canvas-edge-${n}`; }
      input.focus(); input.scrollIntoView({block:'nearest'});
      setNotice('已选择连接端点。请确认新边标识，然后点击“添加边”；引擎成功前图不会改变。', 'warning');
    },
    async retarget(id,from,to) {
      if (!session || session.draft.schema !== 'bugu.sme.web-draft/v3' || isBusy()) return;
      const draft=session.draft, edge=draft.edges.find(e=>e.id===id); if(!edge)return;
      await sendCommand({type:'retarget',edgeId:id,expectedFrom:edge.from,expectedTo:edge.to,newFrom:from,newTo:to,expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256});
    },
  });
}
function canSwapGraphSounds(draft: DraftV3): boolean {
  return canArrangeGraph(draft)&&draft.layer_sound_swap?.schema==='bugu.sme.layer-sound-swap/v1'&&draft.layer_sound_swap.different_states===true&&(!draft.stinger_overlay||canArrangeStinger(draft))&&!draft.fixed_sidechain;
}
function renderGraphSoundSwap(binding: string, draft: DraftV3): void {
  const form=node('form','graph-edge graph-sound-swap');form.dataset.command='swap-layer-sounds';form.setAttribute('aria-label','交换两个状态的音轨音源');
  form.append(node('h3','','交换音源'),node('p','muted','选择不同状态中的两条已有音轨。仅交换音源引用，保留音轨位置、增益和媒体文件；作为一次编辑，可撤销。另存并重新构建后离线试听。'));
  const supported=canSwapGraphSounds(draft);
  const choices=draft.states.flatMap(state=>state.layers.map(layer=>({state,layer})));
  const controls=[node('select'),node('select')];
  for(const [i,control] of controls.entries()){
    control.id=`graph-sound-swap-${i===0?'a':'b'}`;control.required=true;control.dataset.structuralBlocked=String(!supported);
    const label=node('label','',`音轨 ${i===0?'A':'B'}（状态 / 音轨 / 当前音源）`);label.htmlFor=control.id;
    const empty=node('option','','请选择音轨');empty.value='';control.append(empty);
    for(const {state,layer} of choices){const option=node('option','',`${state.name} (${state.id}) / ${layer.name} (${layer.id}) / ${layer.sound_name} (${layer.sound_id})`);option.value=layer.id;control.append(option);}
    control.value='';form.append(label,control);
  }
  const summary=node('p','mono');summary.setAttribute('aria-live','polite');
  const apply=node('button','button accent','交换音源');apply.type='submit';apply.id='graph-sound-swap-apply';
  const clear=node('button','button','清空选择');clear.type='button';clear.id='graph-sound-swap-clear';
  const problem=node('p','field-error');problem.setAttribute('role','alert');
  const pair=()=>controls.map(control=>choices.find(choice=>choice.layer.id===control.value));
  const refresh=()=>{
    const [a,b]=pair(),valid=Boolean(supported&&a&&b&&a.state.id!==b.state.id&&a.layer.id!==b.layer.id&&a.layer.sound_id!==b.layer.sound_id);
    apply.dataset.structuralBlocked=String(!valid);clear.dataset.structuralBlocked=String(!controls.some(control=>control.value));
    summary.textContent=a&&b?`A：${a.state.id} / ${a.layer.id} / ${a.layer.sound_id} ↔ B：${b.state.id} / ${b.layer.id} / ${b.layer.sound_id}`:'尚未选择完整音轨对。';
    problem.textContent=!supported?'此项目或原生工具尚未提供音源交换。':a&&b&&!valid?'请选择不同状态、不同音源的两条音轨。':'';
    render();
  };
  clearGraphSoundSwap=()=>{for(const control of controls)control.value='';refresh();};
  for(const control of controls)control.addEventListener('change',refresh);
  clear.addEventListener('click',()=>{if(!isBusy()&&!clear.disabled)clearGraphSoundSwap?.();});
  form.addEventListener('submit',event=>{
    event.preventDefault();
    if(!session||session.draft.schema!=='bugu.sme.web-draft/v3'||isBusy()||apply.disabled)return;
    const current=session.draft;
    if(binding!==`${session.id}:${session.revision}:${current.draft_sha256}:${current.policy_sha256}`){clearGraphSoundSwap?.();return;}
    const [a,b]=pair();if(!a||!b)return;
    void sendCommand({type:'swap-layer-sounds',stateAId:a.state.id,segmentAId:a.state.segment_id,layerAId:a.layer.id,expectedSoundAId:a.layer.sound_id,stateBId:b.state.id,segmentBId:b.state.segment_id,layerBId:b.layer.id,expectedSoundBId:b.layer.sound_id,expectedSourceSha256:current.draft_sha256,expectedPolicySha256:current.policy_sha256});
  });
  apply.dataset.structuralBlocked='true';clear.dataset.structuralBlocked='true';
  summary.textContent='尚未选择完整音轨对。';if(!supported)problem.textContent='此项目或原生工具尚未提供音源交换。';
  form.append(summary,apply,clear,problem);element('graph-structure').append(form);
}
function canEditGraphGain(draft: DraftV3): boolean {
  const c=draft.layer_gain_edit;
  if(usesFixedMeter(draft)&&!canArrangeGraph(draft))return false;
  return c?.schema==='bugu.sme.layer-gain-edit/v1'&&c.min_db===-60&&c.max_db===0&&c.step_db===1&&(!draft.stinger_overlay||canEditStinger(draft)&&isConstantTempoStinger(draft))&&!draft.fixed_sidechain;
}
function validGraphMembershipReference(id: string): boolean {
  return Boolean(id) && new TextEncoder().encode(id).length <= 128 && !/[\u0000-\u001f\u007f\ud800-\udfff]/u.test(id);
}
function validGraphLayerId(id: string): boolean {
  return validGraphMembershipReference(id) && !/[\u0080-\u009f]/u.test(id);
}
function canEditGraphMembership(draft: DraftV3): boolean {
  if (!canArrangeGraph(draft)) return false;
  const capability = draft.layer_membership_edit;
  if (!capability || capability.schema !== 'bugu.sme.layer-membership-edit/v1' || capability.min_tracks !== 1 || capability.max_tracks !== 4 || capability.max_total_tracks !== 16 || !Array.isArray(capability.available_sound_ids) || (draft.stinger_overlay && !canArrangeStinger(draft)) || draft.fixed_sidechain) return false;
  const active = draft.states.flatMap(state => state.layers.map(layer => layer.sound_id));
  const all = [...active, ...capability.available_sound_ids];
  return draft.states.every(state => state.layers.length >= 1 && state.layers.length <= 4) && active.length <= 16 && all.length === 16 && new Set(all).size === 16 && all.every(id => typeof id === 'string' && validGraphMembershipReference(id));
}
function freshGraphLayerId(draft: DraftV3, id: string): boolean {
  const known = new Set([...draft.states.flatMap(state => [state.id, state.segment_id, ...state.layers.flatMap(layer => [layer.id, layer.sound_id])]), ...draft.edges.map(edge => edge.id), ...(draft.layer_membership_edit?.available_sound_ids || []), ...(draft.cue_timing?.states.map(cue => cue.cue) || [])]);
  return validGraphLayerId(id) && !known.has(id);
}
function membershipBindingCurrent(binding: string, epoch: number): boolean {
  return Boolean(epoch === sessionEpoch && session && session.draft.schema === 'bugu.sme.web-draft/v3' && binding === `${session.id}:${session.revision}:${session.draft.draft_sha256}:${session.draft.policy_sha256}` && canEditGraphMembership(session.draft));
}
function renderGraphMembership(binding: string, draft: DraftV3, state: DraftV3['states'][number], index: number, card: HTMLElement): void {
  if (!canEditGraphMembership(draft)) { card.append(node('p','muted','此项目或原生工具尚未提供音轨增删。')); return; }
  const epoch = sessionEpoch;
  const focusId = `graph-membership-heading-${index}`;
  const form = node('form', 'graph-membership'); form.dataset.command = 'add-layer'; form.dataset.stateId = state.id;
  form.setAttribute('aria-label', `添加音轨到状态 ${state.id}`);
  const id = node('input'); id.id = `graph-add-layer-id-${index}`; id.required = true; id.autocomplete = 'off';
  const sound = node('select'); sound.id = `graph-add-layer-sound-${index}`; sound.required = true;
  const placeholder = node('option', '', '请选择未分配音源'); placeholder.value = ''; sound.append(placeholder);
  for (const soundId of draft.layer_membership_edit!.available_sound_ids) { const option = node('option', '', soundId); option.value = soundId; sound.append(option); }
  sound.value = '';
  const idLabel = node('label', '', '新音轨标识（唯一，最多 128 UTF-8 字节）'); idLabel.htmlFor = id.id;
  const soundLabel = node('label', '', '保留的未分配音源'); soundLabel.htmlFor = sound.id;
  const apply = node('button', 'button', '添加音轨（可撤销）'); apply.type = 'submit'; apply.dataset.structuralBlocked = 'true';
  const error = node('p', 'field-error'); error.setAttribute('role', 'alert');
  const blocked = [state.layers.length >= 4 ? '当前状态已满（4/4），不能添加。' : '', draft.layer_membership_edit!.available_sound_ids.length === 0 ? '没有未分配音源；先移除一条音轨即可释放其音源。' : ''].filter(Boolean).join(' ');
  for (const control of [id, sound]) control.dataset.structuralBlocked = String(Boolean(blocked));
  const refresh = () => {
    apply.dataset.structuralBlocked = String(Boolean(blocked) || !freshGraphLayerId(draft, id.value) || !draft.layer_membership_edit!.available_sound_ids.includes(sound.value));
    error.textContent = id.value && !freshGraphLayerId(draft, id.value) ? '标识须唯一、不含控制字符且不超过 128 UTF-8 字节；隐藏标识由引擎核验。' : '';
    render();
  };
  id.addEventListener('input', refresh); sound.addEventListener('change', refresh);
  form.addEventListener('submit', event => {
    event.preventDefault();
    if (isBusy() || apply.disabled) return;
    if (!membershipBindingCurrent(binding, epoch)) { error.textContent = '项目版本或编辑能力已改变，请使用当前表单。'; return; }
    if (!freshGraphLayerId(draft, id.value) || !draft.layer_membership_edit!.available_sound_ids.includes(sound.value)) { refresh(); return; }
    void sendCommand({type:'add-layer',stateId:state.id,segmentId:state.segment_id,layerId:id.value,soundId:sound.value,expectedLayerCount:state.layers.length,expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256});
  });
  const heading = node('h4', '', `音轨 ${state.layers.length}/4 · 可用音源 ${draft.layer_membership_edit!.available_sound_ids.length}`); heading.id = focusId; heading.tabIndex = -1;
  for (const control of [id, sound, apply]) control.dataset.membershipFocus = focusId;
  form.append(heading, node('p', 'muted', '增删是写入项目的一次可撤销编辑，不是试听路线选择。添加使用 0 dB 及原生必需总线；原始媒体始终保留。'), idLabel, id, soundLabel, sound, apply, node('p','muted',blocked), error);
  card.append(form);
}
function canEditInitialState(draft: DraftV3): boolean {
  return canArrangeGraph(draft) && draft.initial_state_edit?.schema === 'bugu.sme.initial-state-edit/v1' && (!draft.stinger_overlay || canArrangeStinger(draft)) && !draft.fixed_sidechain;
}
function initialStateReachable(draft: DraftV3, target: string): boolean {
  const seen = new Set([target]);
  for (let i = 0; i < draft.states.length; i++) for (const edge of draft.edges) if (seen.has(edge.from)) seen.add(edge.to);
  return draft.states.some(state => state.id === target) && draft.states.every(state => seen.has(state.id));
}
function renderInitialState(binding: string, draft: DraftV3): void {
  const panel = element('graph-structure');
  if (!canEditInitialState(draft)) { panel.append(node('p', 'muted', '此项目或原生工具尚未提供初始音乐状态编辑。')); return; }
  const epoch = sessionEpoch;
  let cancelled = false;
  let selectionEpoch = 0;
  const form = node('form', 'graph-edge'); form.dataset.command = 'set-initial-state'; form.setAttribute('aria-label', '初始音乐状态');
  const heading = node('h3', '', '初始音乐状态'); heading.id = 'initial-state-heading'; heading.tabIndex = -1;
  const target = node('select'); target.id = 'initial-state-target'; target.required = true;
  for (const state of draft.states) { const option = node('option', '', `${state.name} · ${state.id}`); option.value = state.id; target.append(option); }
  target.value = draft.initial_state;
  const label = node('label', '', '项目开始播放的状态'); label.htmlFor = target.id;
  const apply = node('button', 'button accent', '应用初始状态（可撤销）'); apply.type = 'submit'; apply.dataset.structuralBlocked = 'true';
  const cancel = node('button', 'button', '取消选择'); cancel.type = 'button';
  const problem = node('p', 'field-error'); problem.setAttribute('role', 'alert');
  for (const control of [target, apply, cancel]) control.dataset.membershipFocus = heading.id;
  const reset = () => { selectionEpoch++; target.value = draft.initial_state; apply.dataset.structuralBlocked = 'true'; problem.textContent = ''; render(); };
  clearInitialStateForm = () => { cancelled = true; initialStateFormInvalidated = true; reset(); };
  cancel.addEventListener('click', () => { reset(); target.focus(); });
  form.addEventListener('keydown', event => { if (event.key === 'Escape') { event.preventDefault(); reset(); target.focus(); } });
  target.addEventListener('change', () => {
    selectionEpoch++;
    const reachable = initialStateReachable(draft, target.value);
    apply.dataset.structuralBlocked = String(cancelled || target.value === draft.initial_state || !reachable);
    problem.textContent = reachable ? '' : '所有状态必须能从所选初始状态到达。请先编辑连接，再选择初始状态。'; render();
  });
  form.addEventListener('submit', event => {
    event.preventDefault();
    if (cancelled || epoch !== sessionEpoch || isBusy() || apply.disabled || !session || session.draft.schema !== 'bugu.sme.web-draft/v3') return;
    const current = session.draft;
    if (binding !== `${session.id}:${session.revision}:${current.draft_sha256}:${current.policy_sha256}` || !canEditInitialState(current) || current.initial_state !== draft.initial_state || target.value === current.initial_state || !initialStateReachable(current, target.value)) return;
    const selection = selectionEpoch;
    void sendCommand({type:'set-initial-state',expectedInitialStateId:current.initial_state,initialStateId:target.value,expectedSourceSha256:current.draft_sha256,expectedPolicySha256:current.policy_sha256}, () => !cancelled && selection === selectionEpoch && epoch === sessionEpoch);
  });
  form.append(heading, node('p', 'muted', '保存到项目的真实起始状态；不改变连接或状态顺序。应用后重新保存并构建。试听路线不会自动改写。'), label, target, apply, cancel, problem); panel.append(form);
}
function renderGraph(): void {
  if (!session || session.draft.schema !== 'bugu.sme.web-draft/v3') return;
  const draft = session.draft;
  const epoch = sessionEpoch;
  const binding = `${session.id}:${session.revision}:${draft.draft_sha256}:${draft.policy_sha256}`;
  element('graph-initial').textContent = `初始状态：${draft.initial_state}`;
  if(isAuthoredTiming(draft)){const facts=node('pre','muted',JSON.stringify({Stinger只读:draft.stinger_overlay?.definition??null,侧链只读:draft.fixed_sidechain?.definition??null},null,2));element('graph-structure').append(facts);}
  for (const [stateIndex,state] of draft.states.entries()) {
    const card = node('section', 'graph-state');
    card.append(node('h3', '', state.name), node('p', 'mono', `状态 ${state.id}${state.id === draft.initial_state ? ' · 初始状态' : ''}`), node('p', 'muted', `片段 ${state.segment_id}`));
    const layers = node('ul');
    for (const [layerIndex,layer] of state.layers.entries()) {
      const row=node('li');row.append(node('p','',`${layer.name} · ${layer.id} · ${layer.sound_name} (${layer.sound_id}) · ${layer.gain_db} dB`));
      if (canEditGraphGain(draft)) {
        const form=node('form','graph-gain');form.dataset.command='set-layer-gain';form.dataset.layerId=layer.id;form.setAttribute('aria-label',`音轨增益 ${state.id} / ${layer.id}`);
        const input=node('input');input.id=`graph-gain-${stateIndex}-${layerIndex}`;input.type='number';input.min='-60';input.max='0';input.step='1';input.required=true;input.value=String(layer.gain_db);
        const label=node('label','','音轨增益（整数 dB）');label.htmlFor=input.id;
        const apply=node('button','button','应用增益');apply.type='submit';
        const problem=node('p','field-error');problem.setAttribute('role','alert');
        form.append(label,input,apply,problem);
        form.addEventListener('submit',event=>{
          event.preventDefault();
          if(!session||session.draft.schema!=='bugu.sme.web-draft/v3'||isBusy()||apply.disabled||bootstrap?.capabilities.explicitGraphV3!==true)return;
          const current=session.draft;
          if(binding!==`${session.id}:${session.revision}:${current.draft_sha256}:${current.policy_sha256}`||!canEditGraphGain(current)){problem.textContent='项目版本或编辑能力已改变，请使用当前表单。';return;}
          const liveState=current.states.find(value=>value.id===state.id),liveLayer=liveState?.layers.find(value=>value.id===layer.id);
          if(!liveState||liveState.segment_id!==state.segment_id||!liveLayer||liveLayer.gain_db!==layer.gain_db){problem.textContent='音轨所属状态或当前增益已改变。';return;}
          if(!/^-?(?:0|[1-9][0-9]*)$/.test(input.value)||!Number.isSafeInteger(Number(input.value))||Number(input.value)<-60||Number(input.value)>0){problem.textContent='请输入 -60 至 0 的整数增益。';return;}
          if(Number(input.value)===liveLayer.gain_db){problem.textContent='请先修改增益。';return;}
          problem.textContent='';void sendCommand({type:'set-layer-gain',stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedGainDb:liveLayer.gain_db,gainDb:Number(input.value),expectedSourceSha256:current.draft_sha256,expectedPolicySha256:current.policy_sha256});
        });
        row.append(form);
      }
      if (canEditGraphMembership(draft)) {
        const remove = node('button', 'button graph-remove-layer', '移除音轨（可撤销）'); remove.type = 'button'; remove.dataset.command = 'remove-layer'; remove.dataset.layerId = layer.id; remove.dataset.membershipFocus = `graph-membership-heading-${stateIndex}`;
        remove.setAttribute('aria-label', `移除音轨 ${state.id} / ${layer.id}，保留音源 ${layer.sound_id}`);
        remove.dataset.structuralBlocked = String(state.layers.length <= 1);
        const explanation = node('p', 'muted', state.layers.length <= 1 ? '最后一条音轨不能移除。' : '仅移除此音轨引用，原始媒体不删除；音源返回可用池。');
        const error = node('p', 'field-error'); error.setAttribute('role', 'alert');
        remove.addEventListener('click', () => {
          if (isBusy() || remove.disabled) return;
          if (!membershipBindingCurrent(binding, epoch)) { error.textContent = '项目版本或编辑能力已改变，请使用当前表单。'; return; }
          void sendCommand({type:'remove-layer',stateId:state.id,segmentId:state.segment_id,layerId:layer.id,expectedSoundId:layer.sound_id,expectedGainDb:layer.gain_db,expectedLayerCount:state.layers.length,expectedSourceSha256:draft.draft_sha256,expectedPolicySha256:draft.policy_sha256});
        });
        row.append(remove, explanation, error);
      }
      layers.append(row);
    }
    if (!canEditGraphGain(draft)) card.append(node('p','muted','此项目或原生工具尚未提供音轨增益编辑。'));
    else card.append(node('p','muted','修改写入项目，可撤销；另存并重新构建后离线试听。-60 dB 是衰减，不是静音。'));
    card.append(layers); if (canArrangeGraph(draft)) renderGraphMembership(binding, draft, state, stateIndex, card); element('graph-states').append(card);
  }
  if (canArrangeGraph(draft)) draft.edges.forEach((edge, index) => {
    const form = node('form', 'graph-edge'); form.setAttribute('aria-label', `编辑边 ${edge.id}`);
    form.append(node('h3', '', `边 ${edge.id}`), node('p', 'mono', `当前：${edge.from} → ${edge.to}`));
    const from = node('select'); const to = node('select');
    from.id = `edge-from-${index}`; to.id = `edge-to-${index}`;
    for (const [control, caption] of [[from, '新起点'], [to, '新终点']] as const) {
      const label = node('label', '', caption); label.htmlFor = control.id;
      for (const state of draft.states) { const option = node('option', '', `${state.name} · ${state.id}`); option.value = state.id; control.append(option); }
      control.required = true; form.append(label, control);
    }
    from.value = edge.from; to.value = edge.to;
    const apply = node('button', 'button accent', '应用边端点'); apply.type = 'submit'; form.append(apply);
    const problem = node('p', 'field-error'); problem.setAttribute('role', 'alert'); form.append(problem);
    form.addEventListener('submit', event => {
      event.preventDefault();
      if (!session || session.draft.schema !== 'bugu.sme.web-draft/v3' || isBusy() || apply.disabled || bootstrap?.capabilities.explicitGraphV3 !== true) return;
      const current = session.draft;
      if (binding !== `${session.id}:${session.revision}:${current.draft_sha256}:${current.policy_sha256}`) return;
      const liveEdge = current.edges.find(value => value.id === edge.id);
      if (!liveEdge || !current.states.some(value => value.id === from.value) || !current.states.some(value => value.id === to.value)) return;
      if (from.value === liveEdge.from && to.value === liveEdge.to) { problem.textContent = '请选择不同于当前值的端点。'; return; }
      problem.textContent = '';
      void sendCommand({ type: 'retarget', edgeId: liveEdge.id, expectedFrom: liveEdge.from, expectedTo: liveEdge.to, newFrom: from.value, newTo: to.value, expectedSourceSha256: current.draft_sha256, expectedPolicySha256: current.policy_sha256 });
    });
    element('graph-edges').append(form);
  });
  if (canArrangeGraph(draft)) {
    renderInitialState(binding,draft);
    renderGraphSoundSwap(binding,draft);
  }
  if (canArrangeGraph(draft) || usesConstantTempoStinger(draft)) renderGraphStructure(binding);
  draft.route.state_ids.forEach((id, index) => {
    const outgoing = draft.route.edge_ids[index];
    element('graph-route').append(node('li', 'mono', `${id}${outgoing === undefined ? '' : ` → 边 ${outgoing}`}`));
  });
}
// Structural forms are bound to one authoritative snapshot, never optimistic canvas state.
function renderGraphStructure(binding: string): void {
  if (!session || session.draft.schema !== 'bugu.sme.web-draft/v3') return;
  const draft = session.draft;
  type Graph = typeof draft;
  const panel = element('graph-structure');
  const select = (id: string, choices: { id: string; name?: string }[]): HTMLSelectElement => {
    const control = node('select'); control.id = id; control.required = true;
    for (const choice of choices) { const option = node('option', '', `${choice.name || choice.id}${choice.name ? ` · ${choice.id}` : ''}`); option.value = choice.id; control.append(option); }
    control.value = choices[0]?.id || ''; return control;
  };
  const input = (id: string): HTMLInputElement => { const control = node('input'); control.id = id; control.required = true; control.autocomplete = 'off'; return control; };
  const form = (kind: string, title: string, description: string, fields: [string, HTMLInputElement | HTMLSelectElement][], build: (current: Graph) => Command): void => {
    const form = node('form', 'graph-edge'); form.dataset.command = kind; form.setAttribute('aria-label', title);
    form.append(node('h3', '', title), node('p', 'muted', description));
    for (const [caption, control] of fields) { const label = node('label', '', caption); label.htmlFor = control.id; form.append(label, control); }
    const apply = node('button', 'button accent', title); apply.type = 'submit';
    apply.dataset.structuralBlocked = String(kind === 'set-stinger-overlay' || kind === 'set-fixed-sidechain' ? false : kind === 'merge-state' ? draft.states.length <= 2 || draft.edges.length <= 1 : kind === 'split-state' ? draft.states.length >= 8 || draft.edges.length >= 8 : kind === 'add-edge' ? draft.edges.length >= 8 : draft.edges.length <= 1);
    const problem = node('p', 'field-error'); problem.setAttribute('role', 'alert'); form.append(apply, problem);
    form.addEventListener('submit', event => {
      event.preventDefault();
      if (!session || session.draft.schema !== 'bugu.sme.web-draft/v3' || isBusy() || apply.disabled || bootstrap?.capabilities.explicitGraphV3 !== true) return;
      const current = session.draft;
      if (binding !== `${session.id}:${session.revision}:${current.draft_sha256}:${current.policy_sha256}`) { problem.textContent = '项目版本已改变，请使用当前表单。'; return; }
      try {
        if (current.states.length < 2 || current.states.length > 8 || current.edges.length < 1 || current.edges.length > 8 || current.states.some(state => state.layers.length < 1 || state.layers.length > 4) || current.states.reduce((sum, state) => sum + state.layers.length, 0) > 16) throw new Error('当前图超出 V3 有界编辑范围。');
        const action = build(current); problem.textContent = ''; void sendCommand(action);
      } catch (error) { problem.textContent = errorText(error); }
    });
    panel.append(form);
  };
  const hashes = (current: Graph) => ({ expectedSourceSha256: current.draft_sha256, expectedPolicySha256: current.policy_sha256 });
  if (!isAuthoredTiming(draft) && draft.fixed_sidechain && draft.stinger_overlay && !draft.cue_timing && (!usesConstantSidechain(draft) || canEditConstantSidechain(draft))) {
    // The server validates the exact retained definition; no new graph, WAV,
    // detector preset, or playback capability is created by these controls.
    const definition = JSON.parse(draft.fixed_sidechain.definition) as {music_gain_db:number;sidechain_enabled:boolean};
    const gain = input('fixed-sidechain-music-gain'); gain.type = 'number'; gain.min = '-60'; gain.max = '0'; gain.step = '1'; gain.value = String(definition.music_gain_db);
    const enabled = select('fixed-sidechain-enabled', [{id:'true',name:'启用侧链压缩'},{id:'false',name:'旁路侧链压缩'}]); enabled.value = String(definition.sidechain_enabled);
    form('set-fixed-sidechain', '应用侧链源配置', '仅编辑既有三 Bus 配置的 Music 增益与压缩开关。旁路仍保留该组合声明；保存后可用专用离线构建试听；固定检测预设不支持实时试听或动态调整。', [['Music 增益（整数 dB，-60 至 0）',gain],['侧链压缩',enabled]], current => {
      if (!current.fixed_sidechain || !current.stinger_overlay || current.cue_timing) throw new Error('此项目没有可编辑的固定侧链组合。');
      if (!/^-?(?:0|[1-9][0-9]*)$/.test(gain.value) || !Number.isSafeInteger(Number(gain.value)) || Number(gain.value) < -60 || Number(gain.value) > 0 || !['true','false'].includes(enabled.value)) throw new Error('请输入 -60 至 0 的整数增益，并选择压缩开关。');
      return {type:'set-fixed-sidechain',expectedDefinition:current.fixed_sidechain.definition,musicGainDb:Number(gain.value),sidechainEnabled:enabled.value==='true',...hashes(current)};
    });
  }
  if (usesConstantSidechain(draft)) panel.append(node('p', 'muted', '恒定 BPM 侧链首片：仅布局、Music 增益/旁路、撤销重做、保存重开与默认路线 Build。固定 -18 dB、ratio 4、attack/hold/release/lookahead 0 只读；结构、层增益、Stinger 参数、checkpoint、媒体替换、导出与 Live 不开放。'));
  if (usesConstantSidechain(draft)) panel.append(node('p', 'muted', '触发限制（stable-only）：Stinger 仅在场景稳定时接收；转场请求在途会拒绝（RequestInProgress）。较早的 trigger / next_bar 请求若已在稳定时接受，可随后跨越 fade，但不保证任意时间都能触发。保留原同步方式与默认输入，不自动改时刻或重试；发布成功不等于运行时接收。'));
  if (draft.stinger_overlay && !draft.cue_timing) {
    // The server validates this typed definition and the retained WAV on every
    // preview. The browser edits only id/sync, never media paths or hashes.
    const definition = JSON.parse(draft.stinger_overlay.definition) as {stinger_id:string;source_path:string;audio_sha256:string;frames:number;sync:'immediate'|'next_beat'|'next_bar'};
    const id = input('stinger-id'); id.value = definition.stinger_id;
    const sync = select('stinger-sync', [{id:'immediate',name:'立即（含调度提前量）'},{id:'next_beat',name:'下一拍'},{id:'next_bar',name:'下一小节'}]); sync.value = definition.sync;
    const before = panel.children.length;
    if (!usesConstantSidechain(draft)) form('set-stinger-overlay', '应用 Stinger 定义', `仅编辑已有保留 WAV 的 ID 与同步方式。${definition.source_path} · ${definition.frames} 帧 · mono 48 kHz · SHA256 ${definition.audio_sha256}。${isConstantTempoStinger(draft) ? '不支持更换 Stinger 音源、Cue profile 或 Live；项目包能力须单独启用。' : '不支持上传、导入、Cue profile 或 Live。'}保存仅证明源数据有效，离线运行需独立构建。`, [['16 位小写十六进制 ID',id],['同步',sync]], current => {
      if (!canEditStinger(current) || !current.stinger_overlay || current.cue_timing) throw new Error('此项目未启用已有 Stinger 定义编辑。');
      if (!/^[a-f0-9]{16}$/.test(id.value) || id.value === '0000000000000000' || !['immediate','next_beat','next_bar'].includes(sync.value)) throw new Error('请输入非零 16 位 ID 并选择支持的同步方式。');
      return {type:'set-stinger-overlay',expectedDefinition:current.stinger_overlay.definition,stingerId:id.value,sync:sync.value as 'immediate'|'next_beat'|'next_bar',...hashes(current)};
    });
    for (const control of (panel.children[before]?.querySelectorAll<HTMLButtonElement|HTMLInputElement|HTMLSelectElement>('button,select,input') || [])) control.dataset.overlayEdit = 'true';
    if (usesConstantSidechain(draft) ? isConstantSidechain(draft) && bootstrap?.capabilities.constantTempoStingerSidechainBuildV1 === true : !draft.fixed_sidechain || bootstrap?.capabilities.fixedSidechainBuildV1 === true) {
    const trigger = input('stinger-trigger-frame'); trigger.type = 'number'; trigger.min = '256'; trigger.max = '1048320'; trigger.step = '256'; trigger.value = String(stingerTriggerFrame); trigger.dataset.overlayTrigger = 'true';
    trigger.addEventListener('input', () => { stingerTriggerFrame = Number(trigger.value); draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); render(); });
    const label = node('label', '', '离线触发请求帧（256 对齐；不是实际 onset）'); label.htmlFor = trigger.id;
    panel.append(label, trigger, node('p', '', '保存后使用“构建试听”发布显式 outer package 并运行单 owner 混音。fade 内新请求会拒绝，fade 前已接受请求可与 fade 同时播放。实际 onset、终态和回收以运行回执为准。'));
    }
    if (draft.fixed_sidechain) panel.append(node('p', 'muted', '固定侧链使用专用离线构建；Stinger 的实际信号控制音乐压缩，旁路时仍保留音乐增益。'));
  }
  if (!canArrangeGraph(draft)) return;
  const requireState = (current: Graph, id: string) => {
    const state = current.states.find(value => value.id === id); if (!state) throw new Error('请选择当前图中的状态。'); return state;
  };
  const newIds = (current: Graph, ids: string[]): void => {
    const known = new Set([...current.states.flatMap(state => [state.id, state.segment_id, ...state.layers.flatMap(layer => [layer.id, layer.sound_id])]), ...current.edges.map(edge => edge.id)]);
    if (new Set(ids).size !== ids.length || ids.some(id => !id || new TextEncoder().encode(id).length > 255 || /[\x00-\x1f\x7f]/.test(id) || known.has(id))) throw new Error('新标识及派生标识必须唯一且不含控制字符；隐藏标识由引擎核验。');
  };
  const reachable = (current: Graph, edges: Graph['edges']): void => {
    const seen = new Set([current.initial_state]); let changed = true;
    while (changed) { changed = false; for (const edge of edges) if (seen.has(edge.from) && !seen.has(edge.to)) { seen.add(edge.to); changed = true; } }
    if (current.states.some(state => !seen.has(state.id))) throw new Error('此操作会使状态无法从初始状态到达。');
  };
  const donor = select('split-state-id', draft.states);
  const layer = select('split-layer-id', draft.states[0]?.layers || []);
  donor.addEventListener('change', () => { layer.replaceChildren(); for (const value of draft.states.find(state => state.id === donor.value)?.layers || []) { const option = node('option', '', `${value.name} · ${value.id}`); option.value = value.id; layer.append(option); } layer.value = draft.states.find(state => state.id === donor.value)?.layers[0]?.id || ''; });
  const stateId = input('split-new-state-id'), splitEdge = input('split-new-edge-id');
  form('split-state', '拆分状态', '移动一条已有音轨到新状态，并自动连接原状态 → 新状态。原状态须保留至少一轨。', [['原状态', donor], ['移动音轨', layer], ['新状态标识（ASCII 字母开头，最多 32 字符）', stateId], ['新连接边标识（最多 123 UTF-8 字节）', splitEdge]], current => {
    const state = requireState(current, donor.value);
    if (current.states.length >= 8 || current.edges.length >= 8) throw new Error('拆分后不能超过 8 状态或 8 边。');
    if (state.layers.length < 2 || !state.layers.some(value => value.id === layer.value)) throw new Error('请选择至少两轨的原状态及其现有音轨。');
    if (!/^[A-Za-z][A-Za-z0-9_-]{0,31}$/.test(stateId.value)) throw new Error('新状态标识须以英文字母开头，仅含字母、数字、下划线或连字符，最多 32 字符。');
    if (new TextEncoder().encode(splitEdge.value).length > 123) throw new Error('新边标识 UTF-8 最多 123 字节。');
    newIds(current, [stateId.value, ...['segment', 'selector', 'candidate', 'entry', 'exit'].map(suffix => `${stateId.value}-${suffix}`), splitEdge.value, `${splitEdge.value}-path`]);
    return { type: 'split-state', stateId: state.id, layerId: layer.value, newStateId: stateId.value, newEdgeId: splitEdge.value, ...hashes(current) };
  });
  const leaf = select('merge-state-id', draft.states);
  form('merge-state', '合并叶状态', '仅非初始叶状态且恰有一条入边可合并；全部音轨移回前驱，删除该状态与入边。', [['待合并状态', leaf]], current => {
    const state = requireState(current, leaf.value), incoming = current.edges.filter(edge => edge.to === state.id);
    if (current.states.length <= 2 || current.edges.length <= 1) throw new Error('合并后至少保留 2 状态和 1 边。');
    if (state.id === current.initial_state || current.edges.some(edge => edge.from === state.id) || incoming.length !== 1) throw new Error('只能合并非初始、无出边且恰有一条入边的叶状态。');
    const predecessor = requireState(current, incoming[0].from);
    if (predecessor.layers.length + state.layers.length > 4) throw new Error('合并后前驱状态不能超过 4 条音轨。');
    return { type: 'merge-state', stateId: state.id, expectedPredecessorId: predecessor.id, expectedEdgeId: incoming[0].id, ...hashes(current) };
  });
  const edgeId = input('add-edge-id'), from = select('add-edge-from', draft.states), to = select('add-edge-to', draft.states);
  form('add-edge', '添加边', '连接两个不同的现有状态；禁止重复边。', [['新边标识（最多 123 UTF-8 字节）', edgeId], ['起点', from], ['终点', to]], current => {
    requireState(current, from.value); requireState(current, to.value);
    if (current.edges.length >= 8) throw new Error('最多保留 8 条边。');
    if (from.value === to.value || current.edges.some(edge => edge.from === from.value && edge.to === to.value)) throw new Error('不能添加自环或重复端点的边。');
    if (new TextEncoder().encode(edgeId.value).length > 123) throw new Error('新边标识 UTF-8 最多 123 字节。');
    newIds(current, [edgeId.value, `${edgeId.value}-path`]);
    return { type: 'add-edge', edgeId: edgeId.value, fromId: from.value, toId: to.value, ...hashes(current) };
  });
  const removal = select('remove-edge-id', draft.edges);
  form('remove-edge', '移除边', '至少保留一条边，且所有状态仍须从初始状态可达。', [['待移除边', removal]], current => {
    const edge = current.edges.find(value => value.id === removal.value); if (!edge) throw new Error('请选择当前图中的边。');
    if (current.edges.length <= 1) throw new Error('至少保留 1 条边。');
    reachable(current, current.edges.filter(value => value.id !== edge.id));
    return { type: 'remove-edge', edgeId: edge.id, expectedFrom: edge.from, expectedTo: edge.to, ...hashes(current) };
  });
}
function selectLayer(sceneId: string, layerId: string): void {
  if (isBusy() || session?.draft.schema === 'bugu.sme.web-draft/v3') return;
  if (selected.includes(layerId)) { selected = selected.filter(id => id !== layerId); render(); return; }
  const choices = currentSelections();
  if (choices.length === 1 && choices[0].sceneId === sceneId) {
    setNotice('交换需要两个不同场景。请选择其他场景中的声音，或再次点选 A 取消选择。', 'warning'); return;
  }
  if (selected.length >= 2) selected = [layerId]; else selected.push(layerId);
  render();
}
function refreshProjectChoices(): void {
  const chosen = ui.projects.value || session?.projectId || '';
  ui.projects.replaceChildren();
  if (!bootstrap?.projects.length) ui.projects.append(new Option('暂无已注册项目', ''));
  for (const project of bootstrap?.projects || []) ui.projects.append(new Option(project.name + (project.derived ? ' · 分支' : ''), project.id));
  if ([...ui.projects.options].some(option => option.value === chosen)) ui.projects.value = chosen;
  const chosenRecipe = ui.recipes.value;
  ui.recipes.replaceChildren();
  for (const recipe of bootstrap?.recipes || []) ui.recipes.append(new Option(recipe.name, recipe.id));
  // Preserve an explicit recipe choice. If it disappeared, require a new
  // selection rather than silently submitting a different recipe.
  if (chosenRecipe) ui.recipes.value = chosenRecipe;
  render();
}
async function confirmLeave(message: string, proceed: string): Promise<boolean> {
  if (!isDirty()) return true;
  if (ui.confirm.open) return false;
  const ownerEpoch = sessionEpoch, routeBinding = routeAudition.fingerprint();
  element('confirm-description').textContent = message;
  element('confirm-proceed').textContent = proceed;
  ui.confirm.returnValue = 'cancel';
  return new Promise(resolve => {
    ui.confirm.addEventListener('close', () => { render(); resolve(ui.confirm.returnValue === 'confirm' && ownerEpoch === sessionEpoch && routeBinding === routeAudition.fingerprint()); }, { once: true });
    ui.confirm.showModal(); render();
  });
}
async function startOperation(kind: OperationKind, path: string, values: Record<string, unknown>, stillCurrent?: () => boolean): Promise<void> {
  if (isBusy() || (stillCurrent && !stillCurrent())) return;
  if (recoveryUnavailable || !recovery?.instanceId) {
    loading = true; render();
    await refreshRecovery();
    loading = false; render();
    if (recoveryUnavailable || !recovery?.instanceId) {
      setNotice('尚不能确认本地服务身份，未发送请求。连接恢复后可重新开始操作。', 'warning');
      return;
    }
    if (isBusy() || (stillCurrent && !stillCurrent())) return;
  }
  const id = requestId();
  pending = { kind, serverInstanceId: recovery?.instanceId, requestId: id, path, body: { ...values, ...((kind === 'stinger-checkpoint' || kind === 'stinger-sidechain-attach') ? { instanceId: recovery!.instanceId } : {}), requestId: id }, operationId: null, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false };
  clearPortableExport(); clearRuntimeExport();
  if (kind === 'checkpoint' || (kind === 'stinger-checkpoint' || kind === 'stinger-sidechain-attach')) { checkpointOwners.set(pending, { epoch: sessionEpoch, document: draftDocumentIdentity(session) }); draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); }
  invalidateBuildQuality();
  if (kind !== 'inspect-runtime') invalidateRuntimeTimeline();
  if (kind === 'inspect-runtime') { timelineBindings.set(pending, runtimeTimelineBinding()); timelineRefreshBindings.set(pending, runtimeTimelineAuthorityBinding()); }
  if (kind === 'inspect-build') qualityBindings.set(pending, qualityBinding());
  if (kind === 'export') exportBindings.set(pending, portableBinding());
  if (kind === 'runtime-export') runtimeExportBindings.set(pending, runtimeBinding());
  if (kind === 'build') buildRouteBindings.set(pending, routeAudition.fingerprint());
  if (kind === 'draft-audition') {
    draftAuditionEpoch++;
    draftAuditionOwners.set(pending, draftAuditionOwner());
    draftAudioBinding = null; invalidateAudio(true);
  }
  savePending(); render();
  await submitPending();
}
async function submitPending(): Promise<void> {
  const operation = pending;
  if (!operation || polling || submitting === operation) return;
  if(operation.kind==='authored-init'){if(operation.operationId){await pollPending();return;}if(operation.uncertain){setNotice('作者副本请求结果未知，已保留记录。请核对原服务回执，不自动重新发布。','warning');return;}}
  if ((operation.kind === 'stinger-media-replace' || (operation.kind === 'stinger-checkpoint' || operation.kind === 'stinger-sidechain-attach')) && operation.operationId) { await pollPending(); return; }
  if (isStemUpload(operation) && (!stemCapability(isStemCheck(operation) ? 'check-stems' : 'create') ||
      (stemOwners.has(operation) && stemOwners.get(operation) !== sessionEpoch))) {
    operation.uncertain = true; savePending();
    setNotice('音源操作能力或当前工作副本已变化。原请求已保留，未重发；请核对原服务输出与回执。', 'warning');
    render(); return;
  }
  if (!canResubmitPending(operation, recoveryUnavailable ? null : recovery?.instanceId || null)) {
    operation.uncertain = true; savePending();
    setNotice('此未知请求属于未确认或不同的服务实例，不能安全重发。原请求记录已保留；请核对原服务的输出与回执，不要重复另存或创建。', 'warning');
    log('跨服务或缺少服务身份的请求已阻止重发。', 'recovery_instance_mismatch', 'warning');
    render(); return;
  }
  if (isStemUpload(operation) && !stemPayloads.has(operation)) {
    operation.uncertain = true; savePending();
    setNotice('原音源请求已保留。WAV 未保存在浏览器中，请打开「从自己的 WAV 新建」逐槽重新选择原文件，再核对并恢复。', 'warning');
    render(); return;
  }
  if (operation.kind === 'stinger-media-replace' && !replacePayloads.has(operation)) { operation.uncertain = true; savePending(); setNotice('原替换请求已保留，请重选完全相同 WAV 恢复同一请求，不要重复创建副本。', 'warning'); render(); return; }
  if (operation.kind === 'stinger-attach' && !attachPayloads.has(operation)) {
    operation.uncertain = true; savePending(); setNotice('原 Stinger 请求已保留，WAV 未保存在浏览器中。请重选原 WAV 核对并恢复同一请求；不要重复创建副本。', 'warning'); render(); return;
  }
  if (operation.kind === 'media-update' && !mediaPayloads.has(operation)) {
    operation.uncertain = true; savePending(); setNotice('原音源更新请求已保留，刷新后 WAV 不保存在浏览器中。请在操作栏重选原 WAV 以核对并恢复同一请求，或核对原服务的操作、输出与回执，不要重复发布。', 'warning'); render(); return;
  }
  operation.uncertain = false; savePending(); render();
  submitting = operation;
  try {
    const result = operation.kind === 'stinger-media-replace' ? await submitReplaceUpload(operation) : operation.kind === 'stinger-attach' ? await submitAttachUpload(operation) : operation.kind === 'media-update' ? await submitMediaUpload(operation) : isStemUpload(operation) ? await submitStemUpload(operation) : operation.kind === 'import' ? await submitImport(operation) : await api<{ operationId: string }>(operation.path, operation.body);
    if (pending !== operation) return;
    operation.operationId = result.operationId;
    operation.cancellable = operation.kind === 'build' || operation.kind === 'draft-audition' || operation.kind === 'validate' || operation.kind === 'export' || operation.kind === 'runtime-export' || operation.kind === 'inspect-build' || operation.kind === 'inspect-runtime';
    savePending(); render();
    await pollPending();
  } catch (error) { await handlePendingError(error, operation); }
  finally { if (submitting === operation) submitting = null; render(); }
}
async function handlePendingError(error: unknown, operation: Pending, querying = false): Promise<void> {
  if (pending !== operation) return;
  if (querying || isUncertain(error) || ((operation.kind === 'stinger-checkpoint' || operation.kind === 'stinger-sidechain-attach') && error instanceof ApiError && error.code === 'instance_mismatch') || ((operation.kind === 'media-update' || operation.kind === 'stinger-attach' || operation.kind === 'stinger-media-replace' || operation.kind === 'import' || isStemUpload(operation)) && error instanceof ApiError && (error.code === 'import_instance_mismatch' || ((operation.kind === 'stinger-attach' || operation.kind === 'stinger-media-replace') && error.code === 'instance_mismatch')))) {
    operation.uncertain = true; connected = false; invalidateBuildQuality(); invalidateRuntimeTimeline(); draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); savePending();
    setNotice('连接中断，操作结果尚未确认。请重新检查，不要重复另存或关闭项目。', 'warning', true);
    log(errorText(error), 'connection_uncertain', 'warning');
  } else {
    replacePayloads.delete(operation); attachPayloads.delete(operation); mediaPayloads.delete(operation); importFiles.delete(operation); stemPayloads.delete(operation); pending = null; savePending();
    setNotice(errorText(error), 'error');
    log(errorText(error), error instanceof ApiError ? error.code : 'request_failed', 'error');
    if (session && error instanceof ApiError && error.status === 409) {
      try { setSession(await api<SessionSnapshot>(`/api/sessions/${encodeURIComponent(session.id)}`)); } catch { /* The original error remains visible. */ }
    }
  }
  render();
}
async function pollPending(): Promise<void> {
  if (polling || !pending?.operationId) return;
  polling = true;
  const operation = pending;
  try {
    while (pending === operation) {
      const result = await api<OperationSnapshot>(`/api/operations/${encodeURIComponent(operation.operationId!)}`);
      if (pending !== operation) break;
      if (['initial-live','graph-edge-live'].includes(result.kind)) {
        if (result.id !== operation.operationId || !restoreLiveOperation(result)) throw new ApiError(502, 'invalid_response', '实时操作身份无法确认，未恢复播放。');
        pending = null; savePending();
        await recheckCurrentLive();
        break;
      }
      operation.phase = result.phase; operation.cancellable = (isStemUpload(operation) || (operation.kind === 'checkpoint' || (operation.kind === 'stinger-checkpoint' || operation.kind === 'stinger-sidechain-attach') || operation.kind === 'media-update' || operation.kind === 'stinger-attach' || operation.kind === 'stinger-media-replace')) ? false : result.cancellable; operation.cancelRequested = result.cancelRequested; operation.uncertain = false;
      savePending(); render();
      if (result.status !== 'running') { await finishOperation(result, operation); break; }
      await new Promise<void>(resolve => window.setTimeout(resolve, 500));
    }
  } catch (error) { await handlePendingError(error, operation, true); }
  finally { polling = false; render(); }
}
async function finishOperation(result: OperationSnapshot, operation: Pending): Promise<void> {
  if (pending !== operation) return;
  if (['initial-live','graph-edge-live'].includes(result.kind) || ['initial-live','graph-edge-live'].includes(operation.kind)) throw new ApiError(502, 'invalid_response', '实时操作必须通过独立关闭回执核对，不能载入离线音频或切换工作副本。');
  if (((operation.kind === 'checkpoint' || (operation.kind === 'stinger-checkpoint' || operation.kind === 'stinger-sidechain-attach') || operation.kind === 'media-update' || operation.kind === 'stinger-attach' || operation.kind === 'stinger-media-replace') || (result.kind === 'checkpoint' || (result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace')) && (result.kind !== operation.kind || result.id !== operation.operationId || !result.sessionId || (operation.path && operation.path !== `/api/sessions/${encodeURIComponent(result.sessionId)}/${result.kind === 'media-update' ? 'update-media' : result.kind === 'stinger-media-replace' ? 'stinger-media-replace' : result.kind === 'stinger-attach' ? 'stinger-attach' : result.kind === 'stinger-sidechain-attach' ? 'stinger-sidechain-attach' : result.kind === 'stinger-checkpoint' ? 'stinger-checkpoint' : 'checkpoint'}`))) throw new ApiError(502, 'invalid_response', '继续编辑副本回执身份不匹配，原请求已保留。');
  if (((result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace') && (result.receiptStatus !== 'persisted' || result.phase === 'custody-unknown' || result.publication?.status === 'unknown' || result.admission?.poisoned || result.admission?.activeOperationId)) {
    throw new ApiError(502, 'invalid_response', '副本发布、回执或进程占用尚未确认。原请求已保留，请核对输出与回执，不要重复发布。');
  }
  if ((operation.kind === 'inspect-build' || result.kind === 'inspect-build') && (result.kind !== operation.kind || result.id !== operation.operationId || !result.sessionId || operation.path !== `/api/sessions/${encodeURIComponent(result.sessionId)}/inspect-build`)) throw new ApiError(502, 'invalid_response', '构建质量回执身份不匹配，原请求已保留。');
  if(result.kind==='authored-init'||operation.kind==='authored-init'){
    if(result.kind!==operation.kind||result.id!==operation.operationId||result.receiptStatus!=='persisted'||result.phase==='custody-unknown'||result.admission?.poisoned||result.admission?.activeOperationId||result.publication?.status==='unknown')throw new ApiError(502,'invalid_response','作者副本发布状态未确认，保留原请求，不切换或重新发布。');
    if(result.status==='succeeded'&&(!result.sessionId||!result.project||result.publication?.status!=='observed'||result.publication.registered!==true||result.publication.purpose!=='authored-init'))throw new ApiError(502,'invalid_response','作者副本缺少已确认注册证据。');
  }
  const recoveredReceipt = operation.requestId === '' && operation.path === '';
  if ((operation.kind === 'inspect-runtime' || result.kind === 'inspect-runtime') && ((!recoveredReceipt && (result.kind !== operation.kind || operation.path !== `/api/sessions/${encodeURIComponent(result.sessionId || '')}/inspect-runtime`)) || result.id !== operation.operationId || !result.sessionId)) throw new ApiError(502, 'invalid_response', '执行时间线回执身份不匹配，原请求已保留。');
  if ((operation.kind === 'draft-audition' || result.kind === 'draft-audition') &&
      ((!recoveredReceipt && (result.kind !== operation.kind || operation.path !== `/api/sessions/${encodeURIComponent(result.sessionId || '')}/draft-audition`)) || result.id !== operation.operationId || !result.sessionId)) {
    throw new ApiError(502, 'invalid_response', '草稿试听回执与原请求身份不一致，未载入音频。');
  }
  if (result.kind === 'check-stems' || isStemCheck(operation) || (isStemCreation(operation) && result.status === 'failed' && result.stemCheck?.status === 'failed' && !result.publication)) {
    await finishStemPreflight(result, operation);
    return;
  }
  if (result.kind === 'stinger-media-replace' && result.status === 'succeeded' && (result.publication?.status !== 'observed' || result.publication.registered !== true || result.publication.purpose !== 'stinger-media-replace')) throw new ApiError(502, 'invalid_response', '替换副本尚无已确认发布回执，未切换项目。');
  if ((result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') && result.status === 'succeeded' && (result.publication?.status !== 'observed' || result.publication.registered !== true || result.publication.purpose !== result.kind)) throw new ApiError(502, 'invalid_response', 'Stinger 副本尚无已确认注册发布回执，未切换项目。');
  // Operation receipts retain historical snapshots. A recovered operation may
  // have completed before later edits, so always fetch the current authority.
  const resultSessionId = result.sessionId || result.session?.id;
  const refreshOwnerEpoch = sessionEpoch, refreshOwnerId = session?.id || null;
  const buildStillOwned = (): boolean => (result.kind === 'checkpoint' || (result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace') ? refreshOwnerEpoch === sessionEpoch && (!refreshOwnerId || refreshOwnerId === resultSessionId) && (!checkpointOwners.has(operation) || ownsCheckpoint(checkpointOwners.get(operation)!)) : isStemCreation(operation) ? refreshOwnerEpoch === sessionEpoch && (!stemOwners.has(operation) || stemOwners.get(operation) === sessionEpoch) : result.kind === 'import' ? refreshOwnerEpoch === sessionEpoch && (!importOwners.has(operation) || importOwners.get(operation) === sessionEpoch) : !['build', 'draft-audition', 'export', 'runtime-export', 'inspect-build', 'inspect-runtime'].includes(result.kind) || (refreshOwnerEpoch === sessionEpoch && (refreshOwnerId === null ? !session : session?.id === refreshOwnerId && session.id === resultSessionId));
  let checkpointApplied = false;
  const draftOwner = draftAuditionOwners.get(operation);
  const refreshStillOwned = (): boolean => pending === operation && buildStillOwned() && (result.kind !== 'inspect-build' || qualityBindings.get(operation) === qualityBinding()) && (result.kind !== 'inspect-runtime' || timelineRefreshBindings.get(operation) === runtimeTimelineAuthorityBinding()) && (result.kind !== 'draft-audition' || !draftOwner || ownsDraftAudition(draftOwner));
  if (resultSessionId && refreshStillOwned() && (result.kind!=='authored-init'||result.status==='succeeded')) {
    try {
      const next = await api<SessionSnapshot>(`/api/sessions/${encodeURIComponent(resultSessionId)}`);
      if (refreshStillOwned()) {
        if(result.kind==='authored-init'&&(next.projectId!==result.project?.id||next.draft.schema!=='bugu.sme.web-draft/v3'||!isAuthoredTiming(next.draft)||next.draft.document_revision!==1||next.generation!==0||next.actionCount!==0||next.draft.can_undo||next.draft.can_redo))throw new ApiError(502,'invalid_response','新作者副本身份或空历史不符，未切换。');
        if (['authored-init', 'open', 'create', 'save-as', 'checkpoint', 'stinger-checkpoint', 'stinger-sidechain-attach', 'media-update', 'stinger-attach', 'stinger-media-replace', 'import'].includes(result.kind)) { routeAudition.reset(); invalidateAudio(true); }
        if (isStemCreation(operation) && result.status === 'succeeded' && ownsStemSelection(stemSelections.get(operation))) clearStemFiles();
        setSession(next);
        if ((result.kind === 'checkpoint' || (result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace')) checkpointApplied = true;
      }
    }
    catch (error) { if(result.kind==='authored-init'&&result.status==='succeeded')throw error; if ((result.kind === 'checkpoint' || (result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace') && result.status === 'succeeded') throw error; log(errorText(error), 'refresh_session_failed', 'warning'); }
  }
  if (pending !== operation) return;
  replacePayloads.delete(operation); attachPayloads.delete(operation); mediaPayloads.delete(operation); importFiles.delete(operation); stemPayloads.delete(operation); pending = null; savePending();
  if (isStemCreation(operation) && result.status === 'succeeded' && ownsStemSelection(stemSelections.get(operation))) clearStemFiles();
  await refreshRecovery();
  if (result.kind === 'draft-audition' && draftOwner && draftOwner.attempt !== draftAuditionEpoch) { render(); return; }
  for (const [index, diagnostic] of result.diagnostics.entries()) {
    const key = `${result.id}:${index}`;
    if (!operationDiagnosticIds.has(key)) {
      operationDiagnosticIds.add(key);
      log(diagnostic.message, diagnostic.code, result.status === 'failed' ? 'error' : result.status === 'cancelled' ? 'warning' : 'info', diagnostic.details);
    }
  }
  if (result.project && bootstrap && !bootstrap.projects.some(project => project.id === result.project!.id)) {
    bootstrap.projects.push(result.project); refreshProjectChoices();
  }
  if (result.publication?.outputRelativePath) {
    log(`输出目录（相对工作目录）：${result.publication.outputRelativePath}`, 'output_location', 'info', { outputRelativePath: result.publication.outputRelativePath, publicationReceiptRelativePath: result.publication.receiptRelativePath });
  }
  if (result.receiptStatus === 'failed') {
    const warning = '操作回执未成功持久化。现有结果不代表验证证据完整；请保留输出与原始日志，核对本地存储问题，不要因回执缺失而重复另存或创建。';
    element('receipt-warning-text').textContent = warning;
    element('receipt-warning').hidden = false;
    log(warning, 'receipt_persistence_failed', 'error');
  }
  if (result.status === 'cancelled') {
    setNotice(`${OP_NAMES[result.kind]}已取消。未完成的结果不会用于试听。`, 'warning');
    log(`${OP_NAMES[result.kind]}已取消。`, 'operation_cancelled', 'warning');
  } else if (result.status === 'failed') {
    const publication = result.publication;
    if (publication?.status === 'observed') {
      const target = publication.purpose === 'private-validation' ? '私有验证分支' : publication.purpose === 'create' ? '新项目' : publication.purpose === 'checkpoint' ? '继续编辑副本' : '另存分支';
      const registration = publication.registered ? '已注册' : '尚未注册';
      setNotice(`${target}已发布，但后续核验未完成，${registration}。已保留输出与回执，请先核对，不要重复另存或创建。`, 'error');
      log('已观察到发布成功，后续失败不能视为回滚。请核对保留的输出与回执。', 'publication_requires_review', 'error', publication);
    } else if (publication?.status === 'unknown') {
      setNotice('发布结果尚未确认。已保留输出与原始回执，请先核对，不要重复另存或创建。', 'error');
      log('发布状态未知，不能假定未保存。', 'publication_unknown', 'error', publication);
    } else {
      setNotice(`${OP_NAMES[result.kind]}未完成。${result.diagnostics[0]?.message || '请查看诊断详情，修正后再试。'}`, 'error');
    }
    if (!result.diagnostics.length) log(`${OP_NAMES[result.kind]}失败，服务未返回详细诊断。`, 'operation_failed', 'error');
  } else {
    if ((result.kind === 'checkpoint' || (result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace') && !checkpointApplied) { setNotice('继续编辑副本操作已完成，但当前工作副本已变化，未切换项目。请在项目列表核对新副本与回执，不要重复创建。', 'warning'); render(); return; }
    const messages: Record<OperationKind, string> = {
      'authored-init':'作者编辑副本已确认发布并注册，原始项目不变；新副本修订1、代数0、空历史。后续另存保留完整历史。',
      'inspect-runtime': '执行时间线检查已完成，请核对报告观察与匹配 WAV。',
      'inspect-build': '构建质量检查已完成，请核对保存的来源数据与使用边界。',
      'prepare-wav': 'WAV 预处理已结束，请在独立预处理窗口核对结果。', 'restore-preparation': '预处理恢复已结束，请在独立预处理窗口核对结果。',
      'check-stems': '音源检查已结束。创建前会重新检查。',
      'graph-edge-live': '单转场实时预览已结束；须核对独立清理回执。', 'initial-live': '实时初始状态已结束；原生清理已确认。', open: '项目已打开。请选择不同场景中的两个声音开始交换。', command: '编辑已应用。声音引用与历史均以引擎返回结果为准。',
      'stinger-media-replace': 'Stinger 音效替换副本已创建并打开。原项目和 16 个场景 WAV 不变；新副本 generation 0、文档 revision 1、空历史，未自动播放。素材权利仅为用户声明。',
      'stinger-attach': 'Stinger 副本已创建并打开。原项目、原媒体和旧历史保持不变；新副本以空撤销/重做开始，未自动播放。素材权利为用户声明。',
      'media-update': '音源更新副本已创建并打开。原保存项目、旧媒体和旧历史保持不变；新副本以空撤销/重做开始。可继续编辑、试听、另存、构建与导出。来源和授权为用户声明，并非独立法律核验。',
      'stinger-sidechain-attach': '音乐侧链副本已创建并打开；原项目及全部音频不变，新副本历史重置，未自动播放。仅支持布局、Music 增益与旁路、撤销重做、保存重开和默认路线 Build。',
      'stinger-checkpoint': 'Stinger 继续编辑副本已创建并打开：固化当前完整草稿，保留原 BPM、Stinger 参数和全部音频；新起点为第 0 代、文档修订 1、空撤销/重做。原项目及历史不变，未自动播放。当前 Plan 仅作为证据，不是旧历史归档；64 动作预算没有放宽。',
      checkpoint: `继续编辑副本「${session?.projectName || ''}」已创建并打开：保留当前图、速度、Cue、布局、增益与媒体策略，新起点为第 0 代、文档修订 1，无旧撤销/重做历史。原保存项目及其已有历史未变。当前 Plan 保留为操作证据，不是完整脏历史归档。`,
      validate: '当前版本已通过真实项目验证。私有验证分支不注册为项目，当前项目代数不变。', 'save-as': '新分支已另存。现在可以构建试听，或从项目列表打开它继续编辑。',
      'runtime-export': '运行资源包已生成，正在核对下载文件。', import: '项目包已导入为独立项目。请重新构建试听；包内 WAV 不作为当前产物。', export: '项目包已生成，正在核对下载文件。', build: 'WAV 已生成，正在加载到试听台。', 'draft-audition': '当前草稿离线 WAV 已生成，正在核对试听产物。未保存或发布项目。', create: '项目已创建并打开。可以开始配器与验证。',
    };
    if (session?.draft.schema === 'bugu.sme.web-draft/v3') {
      messages.open = '显式场景图已打开。可调整已有边的端点，并验证、另存。';
      messages.create = '新的 V3 状态图项目已创建并打开。项目类型已固定，原项目未被修改。';
      messages.command = '图编辑已应用。状态、边、出口 Cue、默认路线与历史以引擎返回结果为准。';
      if (bootstrap?.capabilities.graphBuildV3 !== true) messages['save-as'] = '图项目已另存为新的可编辑分支。本机未启用 V3 图构建能力。';
    }
    if (isStemCreation(operation)) messages.create = '16 个音源已创建为独立 V3 项目。请构建试听；原始 WAV 与授权声明由项目保留。';
    const location = result.publication?.outputRelativePath || result.session?.projectLocation;
    const message = (result.kind === 'save-as' || (result.kind === 'checkpoint' || (result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace') || result.kind === 'create' || result.kind === 'import') && location ? `${messages[result.kind]} 输出目录（相对工作目录）：${location}` : messages[result.kind];
    setNotice(message);
    log(message, `${result.kind}_succeeded`);
    if ((result.kind === 'open' || result.kind === 'create' || result.kind === 'save-as' || (result.kind === 'checkpoint' || (result.kind === 'stinger-checkpoint' || result.kind === 'stinger-sidechain-attach') || result.kind === 'media-update' || result.kind === 'stinger-attach' || result.kind === 'stinger-media-replace') || result.kind === 'import') && session) ui.projects.value = session.projectId;
    if (result.kind === 'inspect-build') acceptBuildQuality(result, operation);
    if (result.kind === 'inspect-runtime') acceptRuntimeTimeline(result, operation);
    if (result.kind === 'runtime-export') {
      const binding = runtimeExportBindings.get(operation);
      if (binding && binding === runtimeBinding() && result.runtimeExport && result.receiptStatus === 'persisted' && !operation.cancelRequested && !result.cancelRequested)
        void loadRuntimeExport(result.runtimeExport, binding);
      else setNotice('运行资源包结果已过期、已取消或已关闭。未载入下载文件，请为当前版本重新导出。', 'warning');
    }
    if (result.kind === 'export') {
      const binding = exportBindings.get(operation);
      if (binding && binding === portableBinding() && result.portableExport && result.receiptStatus === 'persisted') void loadPortableExport(result.portableExport, binding);
      else setNotice('导出已完成，但当前项目、路线或下载记录已变化。未载入旧项目包，请为当前版本重新导出。', 'warning');
    }
    if (result.kind === 'draft-audition') {
      const artifact = result.artifact;
      if (result.receiptStatus === 'persisted' && result.phase === 'complete' && result.cancelRequested === false && result.cancellable === false
        && typeof result.finishedAt === 'string' && Number.isFinite(Date.parse(result.finishedAt)) && !result.publication
        && result.session && draftDocumentIdentity(result.session) === draftDocumentIdentity(session)
        && artifact && isDraftAudio(artifact) && JSON.stringify(result.session.artifact) === JSON.stringify(artifact) && ownsDraftAudition(draftOwner)) {
        draftAudioBinding = { ...draftOwner!, artifact: JSON.stringify(artifact) };
        if (artifactMatchesSelection(artifact)) void loadAudio(artifact);
        else { draftAudioBinding = null; setNotice('草稿试听产物与当前草稿身份不一致。未载入音频，请重新试听当前草稿。', 'warning'); }
      } else setNotice('草稿试听结果未获得当前工作副本、路线与持久回执的完整确认。未载入音频；请核对诊断后重新试听。', 'warning');
    }
    if (result.kind === 'build') {
      const artifact = result.artifact || result.session?.artifact;
      if (artifact && !isDraftAudio(artifact) && (!buildRouteBindings.has(operation) || buildRouteBindings.get(operation) === routeAudition.fingerprint()) && artifactMatchesSelection(artifact)) void loadAudio(artifact);
      else if (artifact) { setNotice('构建已完成，但产物路线与当前选择不同。未载入旧路线音频，请按当前选择重新构建。', 'warning'); }
      else { setNotice('构建返回成功，但没有可用 WAV。请查看诊断后重试。', 'error'); log('构建响应缺少 WAV 产物。', 'missing_wav', 'error'); }
    }
  }
  render();
}
async function cancelOperation(): Promise<void> {
  const operation = pending;
  if (!operation?.operationId || (operation.kind === 'checkpoint' || (operation.kind === 'stinger-checkpoint' || operation.kind === 'stinger-sidechain-attach') || operation.kind === 'media-update' || operation.kind === 'stinger-attach' || operation.kind === 'stinger-media-replace') || isStemUpload(operation) || !operation.cancellable || operation.cancelRequested || cancelSending) return;
  if (operation.kind === 'draft-audition') { draftAuditionEpoch++; draftAudioBinding = null; invalidateAudio(true); }
  if (operation.kind === 'inspect-build') invalidateBuildQuality();
  if (operation.kind === 'inspect-runtime') invalidateRuntimeTimeline();
  cancelSending = true; render();
  try {
    await api<unknown>(`/api/operations/${encodeURIComponent(operation.operationId)}/cancel`, {});
    if (pending === operation) { operation.cancelRequested = true; savePending(); }
  } catch (error) {
    setNotice(`取消请求尚未确认：${errorText(error)}。仍在等待实际操作结果。`, 'warning');
    log(errorText(error), 'cancel_unconfirmed', 'warning');
  } finally { cancelSending = false; render(); }
}
async function applyWaveformExitCue(action: SetExitCueCommand, binding: { sessionId: string; revision: number }): Promise<void> {
  if (!session || session.id !== binding.sessionId || session.revision !== binding.revision || anyLiveActive() || !connected
    || bootstrap?.capabilities.sourceWaveform !== true || bootstrap.capabilities.exitCueTimingV3 !== true) return;
  await sendCommand(action);
}
async function sendCommand(action: Command, stillCurrent?: () => boolean): Promise<void> {
  if (session?.draft.schema === 'bugu.sme.web-draft/v3') {
    const draft = session.draft;
    if (isAuthoredTiming(draft)) {
      if(bootstrap?.capabilities.authoredTimingEditV1!==true||!['set-authored-timing','set-node-position','undo','redo'].includes(action.type))return;
    } else if (usesConstantSidechain(draft)) {
      if (!canEditConstantSidechain(draft) || !['set-node-position','set-fixed-sidechain','undo','redo'].includes(action.type)) return;
    } else {
    if(usesFixedMeter(draft)&&(!canArrangeGraph(draft)||!['set-layer-gain','undo','redo','set-initial-state','add-layer','remove-layer','swap-layer-sounds','set-node-position','retarget','split-state','merge-state','add-edge','remove-edge'].includes(action.type)))return;
    if (usesConstantTempoStinger(draft) && (!canEditStinger(draft) || (!canArrangeStinger(draft) && !['set-layer-gain', 'set-stinger-overlay', 'undo', 'redo'].includes(action.type)))) return;
    if (!canArrangeGraph(draft) && !['set-layer-gain', 'undo', 'redo'].includes(action.type) && !(action.type === 'set-stinger-overlay' && canEditStinger(draft))) return;
    if (draft.constant_tempo && !['set-layer-gain', 'set-stinger-overlay', 'undo', 'redo', 'set-initial-state', 'add-layer', 'remove-layer', 'swap-layer-sounds', 'set-node-position', 'retarget', 'split-state', 'merge-state', 'add-edge', 'remove-edge'].includes(action.type)) return;
    }
  }
  if (!session || isBusy() || (stillCurrent && !stillCurrent())) return;
  const ownerEpoch = sessionEpoch, ownerIdentity = draftDocumentIdentity(session);
  if (session.actionCount >= (session.maxActions ?? bootstrap?.capabilities.maxActions ?? 15) || session.generation >= (bootstrap?.capabilities.maxGenerations ?? 8)) return;
  if (session.draft.schema === 'bugu.sme.web-draft/v3') {
    if (action.type === 'add-layer' || action.type === 'remove-layer') {
      const draft = session.draft, state = draft.states.find(value => value.id === action.stateId);
      if (!canEditGraphMembership(draft) || !state || state.segment_id !== action.segmentId || state.layers.length !== action.expectedLayerCount || action.expectedSourceSha256 !== draft.draft_sha256 || action.expectedPolicySha256 !== draft.policy_sha256) return;
      if (action.type === 'add-layer') {
        if (state.layers.length >= 4 || draft.states.reduce((sum, value) => sum + value.layers.length, 0) >= 16 || !freshGraphLayerId(draft, action.layerId) || !draft.layer_membership_edit!.available_sound_ids.includes(action.soundId)) return;
      } else {
        const layer = state.layers.find(value => value.id === action.layerId);
        if (state.layers.length <= 1 || !layer || layer.sound_id !== action.expectedSoundId || layer.gain_db !== action.expectedGainDb || !Number.isSafeInteger(action.expectedGainDb) || action.expectedGainDb < -60 || action.expectedGainDb > 0) return;
      }
    }
    if (action.type === 'swap-layer-sounds') {
      const draft=session.draft;
      if(!canSwapGraphSounds(draft)||action.stateAId===action.stateBId||action.layerAId===action.layerBId||action.expectedSoundAId===action.expectedSoundBId||action.expectedSourceSha256!==draft.draft_sha256||action.expectedPolicySha256!==draft.policy_sha256)return;
      for(const [stateId,segmentId,layerId,soundId] of [[action.stateAId,action.segmentAId,action.layerAId,action.expectedSoundAId],[action.stateBId,action.segmentBId,action.layerBId,action.expectedSoundBId]]){
        const state=draft.states.find(value=>value.id===stateId),layer=state?.layers.find(value=>value.id===layerId);
        if(!state||state.segment_id!==segmentId||!layer||layer.sound_id!==soundId)return;
      }
    }
    if (action.type === 'set-initial-state') {
      const draft = session.draft;
      if (!canEditInitialState(draft) || action.expectedInitialStateId !== draft.initial_state || action.initialStateId === draft.initial_state || !initialStateReachable(draft, action.initialStateId) || action.expectedSourceSha256 !== draft.draft_sha256 || action.expectedPolicySha256 !== draft.policy_sha256) return;
    }
    if (action.type === 'set-layer-gain') {
      const draft=session.draft,state=draft.states.find(value=>value.id===action.stateId),layer=state?.layers.find(value=>value.id===action.layerId);
      if(!canEditGraphGain(draft)||!state||state.segment_id!==action.segmentId||!layer||layer.gain_db!==action.expectedGainDb||!Number.isSafeInteger(action.gainDb)||action.gainDb < -60||action.gainDb > 0||action.gainDb===layer.gain_db||action.expectedSourceSha256!==draft.draft_sha256||action.expectedPolicySha256!==draft.policy_sha256)return;
    }
    if (action.type === 'set-fixed-sidechain' && (!session.draft.fixed_sidechain || !session.draft.stinger_overlay || session.draft.cue_timing || session.draft.fixed_sidechain.definition !== action.expectedDefinition || action.expectedSourceSha256 !== session.draft.draft_sha256 || action.expectedPolicySha256 !== session.draft.policy_sha256 || !Number.isSafeInteger(action.musicGainDb) || action.musicGainDb < -60 || action.musicGainDb > 0 || typeof action.sidechainEnabled !== 'boolean')) return;
    if (action.type === 'set-stinger-overlay' && (!canEditStinger(session.draft) || session.draft.cue_timing || session.draft.stinger_overlay?.definition !== action.expectedDefinition || action.expectedSourceSha256 !== session.draft.draft_sha256 || action.expectedPolicySha256 !== session.draft.policy_sha256)) return;
    if (action.type === 'set-exit-cue') {
      const timing = session.draft.cue_timing;
      const cues = timing && Array.isArray(timing.states) ? timing.states.filter(item => item.state === action.stateId && item.segment === action.segmentId && item.cue === action.cueId) : [];
      const cue = cues.length === 1 ? cues[0] : null;
      if (bootstrap?.capabilities.exitCueTimingV3 !== true || timing?.schema !== 'bugu.sme.exit-cue-timing/v1' || !cue
        || timing.sample_rate !== 48000 || timing.ppq !== 960 || timing.bpm !== 120 || timing.frames_per_tick !== 25 || timing.min_tick !== 2880 || timing.max_tick !== 4608
        || cue.frame !== cue.tick * 25 || !session.draft.states.some(state => state.id === action.stateId && state.segment_id === action.segmentId)
        || action.expectedSourceSha256 !== session.draft.draft_sha256 || action.expectedPolicySha256 !== session.draft.policy_sha256
        || action.expectedTick !== cue.tick || !Number.isSafeInteger(action.tick) || action.tick < timing.min_tick || action.tick > timing.max_tick || action.tick === cue.tick) return;
    }
    if (action.type === 'set-node-position' && session.draft.author_layout === undefined) { setNotice('当前 V3 工具未提供位置编辑能力，请使用配套的新工具。', 'warning'); return; }
    if (bootstrap?.capabilities.explicitGraphV3 !== true || !['set-initial-state', 'add-layer', 'remove-layer', 'swap-layer-sounds', 'set-layer-gain', 'set-fixed-sidechain', 'set-stinger-overlay', 'set-exit-cue', 'set-node-position', 'retarget', 'split-state', 'merge-state', 'add-edge', 'remove-edge', 'undo', 'redo'].includes(action.type)) return;
  } else if (['set-initial-state', 'add-layer', 'remove-layer', 'swap-layer-sounds', 'set-layer-gain', 'set-fixed-sidechain', 'set-stinger-overlay', 'set-exit-cue', 'set-node-position', 'retarget', 'split-state', 'merge-state', 'add-edge', 'remove-edge'].includes(action.type)) return;
  await startOperation('command', `/api/sessions/${encodeURIComponent(session.id)}/commands`, { expectedRevision: session.revision, action }, () => ownerEpoch === sessionEpoch && ownerIdentity === draftDocumentIdentity(session) && (!stillCurrent || stillCurrent()));
}
function invalidateAudio(clear: boolean): void {
  audioRequest?.abort(); audioRequest = null; audioLoading = false;
  ui.audio.pause();
  ui.audio.removeAttribute('src'); ui.audio.load();
  if (audioUrl) URL.revokeObjectURL(audioUrl);
  audioUrl = null; audioError = null;
  if (clear) { renderedArtifact = null; playedArtifactId = null; }
  ui.audioArt.classList.remove('playing'); renderAudio();
}
async function loadAudio(artifact: Artifact, stillCurrent?: () => boolean): Promise<void> {
  if(artifact.authoredTiming){
    const current=session,epoch=sessionEpoch,proof=artifact.authoredTiming;
    if(!draftArtifactMatches(artifact)||current?.draft.schema!=='bugu.sme.web-draft/v3')return;
    try{
      const overlay=current.draft.stinger_overlay?.definition,sidechain=current.draft.fixed_sidechain?.definition;
      const [overlayHash,sideHash]=await Promise.all([overlay,sidechain].map(text=>text===undefined?Promise.resolve(null):attachDigest(new TextEncoder().encode(text).buffer)));
      if(epoch!==sessionEpoch||current!==session||!draftArtifactMatches(artifact)||stillCurrent&&!stillCurrent())return;
      const audioHash=overlay===undefined?null:JSON.parse(overlay).audio_sha256;
      if(overlayHash!==proof.overlaySha256||sideHash!==proof.sidechainSha256||audioHash!==proof.audioSha256){setNotice('作者构建的实际媒体/组合定义与当前保存源不一致，未加载WAV。','warning');return;}
    }catch{setNotice('无法核验作者构建来源，未加载WAV。','warning');return;}
  }

  if (artifact.constantTempoStingerSidechain) {
    const current = session, epoch = sessionEpoch;
    if (!constantSidechainArtifactMatches(artifact) || current?.draft.schema !== 'bugu.sme.web-draft/v3') return;
    const m = artifact.constantTempoStingerSidechain;
    try {
      const [overlayHash, sideHash] = await Promise.all([current.draft.stinger_overlay!.definition, current.draft.fixed_sidechain!.definition].map(text => attachDigest(new TextEncoder().encode(text).buffer)));
      if (epoch !== sessionEpoch || current !== session || !constantSidechainArtifactMatches(artifact) || stillCurrent && !stillCurrent()) return;
      if (overlayHash !== m.overlaySha256 || sideHash !== m.sidechainDefinitionSha256) { setNotice('侧链构建定义与当前草稿不一致，未读取音频。', 'warning'); return; }
    } catch { setNotice('无法核验侧链定义，未读取音频。', 'warning'); return; }
  }
  if (!artifactMatchesSelection(artifact) || (stillCurrent && !stillCurrent())) return;
  const routeBinding = routeAudition.fingerprint();
  const ownerEpoch = sessionEpoch;
  invalidateAudio(true);
  renderedArtifact = artifact; audioLoading = true; audioError = null;
  const controller = new AbortController(); audioRequest = controller; render();
  try {
    const cap = Math.min(MAX_WAV_BYTES, bootstrap?.limits.wavBytes ?? MAX_WAV_BYTES);
    if (artifact.bytes > cap) throw new Error('WAV 超出 8 MiB 本地试听上限。');
    const response = await fetch(`/api/artifacts/${encodeURIComponent(artifact.id)}`, { mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: { 'X-Bugu-Token': token }, signal: controller.signal });
    if (!response.ok) throw new Error(`无法读取 WAV（${response.status}）。`);
    // This endpoint sends a fixed-length, unencoded body. Enforce framing before
    // native consumption so the 8 MiB cap still applies. Chromium 149 can cancel
    // its byte consumer while closing a JS stream at EOF, before load completion.
    const sizeText = response.headers.get('Content-Length');
    if (sizeText === null || !/^[1-9][0-9]*$/.test(sizeText)) throw new Error('WAV 响应缺少明确的固定长度，已停止读取。');
    const size = Number(sizeText);
    if (size > cap) throw new Error('WAV 超出 8 MiB 本地试听上限。');
    if (size !== artifact.bytes) throw new Error('WAV 响应长度与构建记录不一致，已停止读取。');
    const encoding = response.headers.get('Content-Encoding');
    if ((encoding !== null && encoding.toLowerCase() !== 'identity') || response.headers.get('Transfer-Encoding') !== null) throw new Error('WAV 响应不是未编码的固定长度数据，已停止读取。');
    if (!response.body) throw new Error('本地服务未返回 WAV 数据。');
    const data = new Uint8Array(await response.arrayBuffer());
    const bytes = data.byteLength;
    if (bytes !== artifact.bytes) throw new Error('WAV 长度与构建记录不一致，请重新构建。');
    if (bytes < 12 || String.fromCharCode(...data.slice(0, 4)) !== 'RIFF' || String.fromCharCode(...data.slice(8, 12)) !== 'WAVE') throw new Error('构建产物不是受支持的 WAV 文件。');
    const digest = [...new Uint8Array(await crypto.subtle.digest('SHA-256', data))].map(value => value.toString(16).padStart(2, '0')).join('');
    if (digest !== artifact.sha256) throw new Error('WAV 哈希与构建记录不一致，已停止载入。');
    if (controller.signal.aborted || audioRequest !== controller || ownerEpoch !== sessionEpoch || routeBinding !== routeAudition.fingerprint() || !artifactMatchesSelection(artifact) || (stillCurrent && !stillCurrent())) return;
    audioUrl = URL.createObjectURL(new Blob([data], { type: 'audio/wav' }));
    ui.audio.src = audioUrl; ui.audio.load(); audioLoading = false;
    setNotice('WAV 已核对并载入。点击试听台中的播放按钮开始试听。');
    log(`WAV 已载入（${(bytes / 1024).toFixed(0)} KiB），文件 SHA-256 核对一致。`, 'wav_loaded');
  } catch (error) {
    if (controller.signal.aborted || audioRequest !== controller || ownerEpoch !== sessionEpoch || routeBinding !== routeAudition.fingerprint() || !artifactMatchesSelection(artifact) || (stillCurrent && !stillCurrent())) return;
    controller.abort(); // Stop any unread response rejected by the framing checks.
    audioLoading = false; audioError = errorText(error);
    setNotice(`音频加载失败：${audioError}`, 'error'); log(audioError, 'wav_load_failed', 'error');
  } finally { if (audioRequest === controller) audioRequest = null; render(); }
}
function timeLabel(value: number): string {
  if (!Number.isFinite(value) || value < 0) return '00:00';
  const seconds = Math.floor(value); return `${String(Math.floor(seconds / 60)).padStart(2, '0')}:${String(seconds % 60).padStart(2, '0')}`;
}
function renderAudio(): void {
  const current = isAudioCurrent();
  const draftProof = renderedArtifact?.constantTempoStingerDraft ?? renderedArtifact?.draftAudition;
  const provenance = draftProof ? '当前草稿试听（未保存）' : renderedArtifact?.authoredTiming ? '此构建输出（已保存版本，非素材试听）' : '已保存版本构建';
  const stale = Boolean(renderedArtifact && !artifactMatchesSelection(renderedArtifact));
  const status = element('audio-status');
  status.textContent = audioLoading ? '正在载入' : audioError ? '加载失败' : stale ? '旧版本 · 已停止' : current ? (ui.audio.paused ? '可试听' : '播放中') : '尚无音频';
  status.className = `pill ${audioError ? 'error' : stale ? 'warning' : current ? 'success' : 'neutral'}`;
  element('audio-title').textContent = stale ? '版本或试听路线已改变，请重新构建' : current ? `${session?.projectName || '场景'} · ${provenance} WAV` : audioError ? 'WAV 暂不可播放' : audioLoading ? '正在核对并载入 WAV' : !draftAuditionProblem() ? '试听当前草稿，聆听真实结果' : '构建输出 WAV，聆听真实结果';
  element('audio-detail').textContent = audioError || (stale ? '旧音频与当前工作副本或所选路线不一致。请按当前版本和路线重新构建试听。' : current ? `${provenance} · 原生离线 WAV · 非实时预览 · SHA ${renderedArtifact!.sha256.slice(0, 12)}… · ${(renderedArtifact!.bytes / 1024).toFixed(0)} KiB` : session && !draftAuditionProblem() ? '可直接试听当前草稿，不保存、不发布，也不会自动播放。保存后构建仍是独立操作。' : session && !session.saved ? '先另存当前版本，再构建 WAV。不会自动播放。' : '构建输出 WAV，非实时引擎预览。成功后点击播放。');
  const routeLabel = current && renderedArtifact?.routeAudition ? `${renderedArtifact.routeAudition.mode === 'custom' ? '自定义路线' : '引擎默认路线'}：${renderedArtifact.routeAudition.stateIds.join(' → ')} · Stop 请求帧 ${renderedArtifact.routeAudition.stopAtFrame}（非实际停止帧）` : '';
  if (routeLabel) element('audio-detail').textContent += ` · ${routeLabel}`;
  ui.audio.setAttribute('aria-label', current ? `${session?.projectName || '场景'} · ${provenance} · ${routeLabel || '已核验的 WAV'} 播放器` : '尚无匹配当前版本与路线的 WAV');
  element('audio-revision').textContent = renderedArtifact ? `${provenance} · 修订 ${renderedArtifact.revision}${draftProof ? ` · 基线修订 ${draftProof.savedRevision} · 文档修订 ${draftProof.documentRevision} · 代数 ${draftProof.generation} · ${draftProof.actionCount} 动作 · 源码${draftProof.sourceDirty ? '已修改' : '未修改'} / 历史${draftProof.historyDirty ? '已修改' : '未修改'} · Plan ${draftProof.draftPlanSha256.slice(0, 12)}… · 不可导出或用于 Live` : ''}${renderedArtifact.overlay ? ` · Stinger 请求 ${renderedArtifact.overlay.requestedFrame} → 实际 ${renderedArtifact.overlay.effectiveFrame}；终态 ${renderedArtifact.overlay.boundaryFrame}，回收 ${renderedArtifact.overlay.drainedFrame}，已确认。回执核验，不等同独立 PCM oracle。` : ''}` : '无音频';
  ui.stop.disabled = !current;
  const duration = Number.isFinite(ui.audio.duration) ? ui.audio.duration : 0;
  element('audio-time').textContent = `${timeLabel(ui.audio.currentTime)} / ${timeLabel(duration)}`;
  ui.audioProgress.max = duration || 1; ui.audioProgress.value = current ? ui.audio.currentTime : 0;
}
function nameError(value: string): string | null {
  return /^[A-Za-z0-9][A-Za-z0-9 _-]{0,47}$/.test(value) && value === value.trim() ? null : '名称应为 1–48 个英文字母、数字、空格、连字符或下划线，以字母或数字开头，末尾不能有空格。';
}
function showSave(): void {
  if (!session || isBusy() || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || stemOpening || stemDialog.open || ui.save.disabled) return;
  ui.saveName.value = `scene-${new Date().toISOString().replace(/[-:]/g, '').slice(0, 15).replace('T', '-')}`;
  element('save-error').hidden = true; ui.saveDialog.showModal(); ui.saveName.focus(); ui.saveName.select();
}
function allowedCreateProfile(value: string): value is CreateProfile {
  return value === 'recipe' || (bootstrap?.capabilities.graphCreateV3 === true && (value === 'graph-v3' || value === 'graph-cue-v3'));
}
function createError(message: string): void {
  element('create-error').textContent = message; element('create-error').hidden = false;
}
function renderCreateControls(): void {
  const graphCreate = bootstrap?.capabilities.graphCreateV3 === true;
  for (const option of ui.createProfile.options) option.disabled = option.value !== 'recipe' && !graphCreate;
  const profile = ui.createProfile.value;
  const graph = profile === 'graph-v3' || profile === 'graph-cue-v3';
  const cue = profile === 'graph-cue-v3';
  element('create-profile-hint').textContent = !allowedCreateProfile(profile)
    ? '此项目类型当前不可用。请明确选择保持配方 V1/V2，或连接支持新建状态图的服务；不会自动改用其他类型。'
    : !graph ? `按所选配方版本新建：V1 固定轨数，V2 可增减音轨。${graphCreate ? '' : '本机未启用状态图新建能力，保持原有 V1/V2 创建方式。'}`
    : `从所选配方音源新建独立 V3 状态图，兼容性由原生创建工具核验。${cue ? '出口 Cue 仅支持 2880–4608 tick；当前原生时基固定 120 BPM、960 PPQ、48 kHz（25 帧/tick），不是自由速度或通用时间线。' : '创建普通状态图，不含出口 Cue 时间编辑。'}${bootstrap?.capabilities.graphBuildV3 === true ? '创建后可另存并构建 WAV。' : '本机尚未启用 V3 构建运行能力，创建与编辑不代表可构建试听。'}`;
  const stale = createBinding !== null && createBinding !== sessionEpoch;
  const disabled = isBusy() || stale;
  ui.recipes.disabled = disabled; ui.createProfile.disabled = disabled; ui.createName.disabled = disabled;
  ui.createSubmit.disabled = disabled || createBinding === null || !allowedCreateProfile(profile) || !bootstrap?.recipes.some(recipe => recipe.id === ui.recipes.value);
  if (stale && ui.createDialog.open) createError('当前工作副本已变化。请取消并重新打开新建窗口，确认后再创建。');
}
function dismissCreate(): void {
  createBinding = null;
  ui.createDialog.close();
  renderCreateControls();
}
async function showCreate(): Promise<void> {
  if (!bootstrap?.recipes.length || isBusy() || stemOpening || stemDialog.open || createOpening || ui.createDialog.open || ui.confirm.open || ui.saveDialog.open || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open) return;
  createOpening = true;
  const openingEpoch = sessionEpoch;
  render();
  try {
    if (!await confirmLeave('当前配器还有未另存修改。创建并打开新项目后，当前工作区将切换到新项目。', '继续创建新项目')) return;
    if (isBusy() || openingEpoch !== sessionEpoch || !bootstrap?.recipes.length) return;
    createBinding = sessionEpoch;
    ui.createName.value = ''; element('create-error').hidden = true;
    renderCreateControls(); ui.createDialog.showModal(); ui.createName.focus();
  } finally { createOpening = false; render(); }
}
ui.open.addEventListener('click', async () => {
  const projectId = ui.projects.value, ownerEpoch = sessionEpoch;
  if (!projectId || isBusy()) return;
  if (!await confirmLeave('当前配器还有未另存修改。打开其他项目会离开这份工作副本；选择留下可继续编辑或先另存。', '离开并打开项目')) return;
  await startOperation('open', '/api/sessions', { projectId }, () => ownerEpoch === sessionEpoch && projectId === ui.projects.value);
});
ui.close.addEventListener('click', async () => {
  if (Boolean(wavPreparation?.busy()) || stemPreparing || importPreparing || loading || pending !== null || !session || session.locked) return;
  const ownerEpoch = sessionEpoch;
  if (!await confirmLeave('当前配器还有未另存修改。关闭后将离开这份工作副本；原项目不会被修改。', '放弃修改并关闭')) return;
  if (ownerEpoch !== sessionEpoch || Boolean(wavPreparation?.busy()) || loading || pending !== null || !session || session.locked) return;
  stopAllLive(); resetIdleLiveStatus('项目已关闭，浏览器实时输出已停止。'); session = null; sessionEpoch++; routeAudition.reset(); selected = []; store(STORAGE.session, null); invalidateAudio(true); renderScenes(); render();
  setNotice('项目已关闭。原项目未被修改。');
  await refreshRecovery();
});
ui.projects.addEventListener('change', () => { invalidateAuthoredInitSource(); mediaCatalog?.stopPlayback(); sourceWaveform?.destroy(); sourceWaveform=null; clearGraphSoundSwap?.(); render(); });
ui.newProject.addEventListener('click', () => { void showCreate(); });
ui.swap.addEventListener('click', async () => {
  const pair = currentSelections();
  if (pair.length !== 2 || pair[0].sceneId === pair[1].sceneId || ui.swap.disabled) return;
  await sendCommand({ type: 'swap', layerAId: pair[0].layer.id, layerBId: pair[1].layer.id, expectedSoundAId: pair[0].layer.sound_id, expectedSoundBId: pair[1].layer.sound_id });
});
ui.exchange.addEventListener('click', async () => {
  const pair = currentSelections();
  if (pair.length !== 2 || pair[0].sceneId === pair[1].sceneId || ui.exchange.disabled) return;
  await sendCommand({ type: 'exchange', layerAId: pair[0].layer.id, layerBId: pair[1].layer.id, expectedSegmentAId: pair[0].sceneId, expectedSegmentBId: pair[1].sceneId });
});
removeTrack.addEventListener('click', () => {
  const choices = currentSelections();
  if (!session || session.draft.schema !== 'bugu.sme.web-draft/v2' || isBusy() || removeTrack.disabled || choices.length !== 1) return;
  const choice = choices[0];
  if (session.draft.scenes.find(value => value.id === choice.sceneId)!.layers.length <= 1) return;
  void sendCommand({ type: 'remove-track', layerId: choice.layer.id, expectedSegmentId: choice.sceneId, expectedSoundId: choice.layer.sound_id });
});
addTrackId.addEventListener('input', () => addTrackId.setCustomValidity(''));
addTrackForm.addEventListener('submit', event => {
  event.preventDefault();
  if (!session || session.draft.schema !== 'bugu.sme.web-draft/v2' || isBusy() || addTrack.disabled || trackBinding !== `${session.id}:${session.revision}`) return;
  const scene = session.draft.scenes.find(value => value.id === addTrackScene.value);
  const sound = session.draft.available_sounds?.find(value => value.id === addTrackSound.value);
  if (!scene || scene.layers.length >= 4 || !sound) return;
  const layerId = addTrackId.value;
  if (!layerId || new TextEncoder().encode(layerId).length > 255 || /[\x00-\x1f\x7f]/.test(layerId) || session.draft.scenes.some(value => value.layers.some(layer => layer.id === layerId))) {
    addTrackId.setCustomValidity('请输入新的唯一音轨标识（UTF-8 最多 255 字节，不含控制字符）。'); addTrackId.reportValidity(); return;
  }
  void sendCommand({ type: 'add-track', segmentId: scene.id, layerId, soundId: sound.id, expectedLayerCount: scene.layers.length });
});
gainInput.addEventListener('input' , () => gainInput.setCustomValidity(''));
gainForm.addEventListener('submit', event => {
  event.preventDefault();
  const pair = currentSelections();
  if (!session || pair.length !== 1 || gainApply.disabled || isBusy()) return;
  const gainDb = gainInput.valueAsNumber;
  if (!Number.isInteger(gainDb) || gainDb < -60 || gainDb > 0) {
    gainInput.setCustomValidity('请输入 -60 至 0 的整数 dB。'); gainInput.reportValidity(); return;
  }
  if (gainDb === pair[0].layer.gain_db) {
    gainInput.setCustomValidity('请选择不同于当前值的增益。'); gainInput.reportValidity(); return;
  }
  void sendCommand({ type: 'gain', layerId: pair[0].layer.id, expectedGainDb: pair[0].layer.gain_db, gainDb });
});
ui.clear.addEventListener('click', () => { if (!isBusy()) { selected = []; render(); } });
ui.undo.addEventListener('click', () => { if (!ui.undo.disabled) void sendCommand({ type: 'undo' }); });
ui.redo.addEventListener('click', () => { if (!ui.redo.disabled) void sendCommand({ type: 'redo' }); });
ui.validate.addEventListener('click', () => { if (session && !ui.validate.disabled) void startOperation('validate', `/api/sessions/${encodeURIComponent(session.id)}/validate`, { expectedRevision: session.revision }); });
ui.build.addEventListener('click', () => {
  if (!session || ui.build.disabled || isBusy() || !routeAudition.canBuild()) return;
  const overlay = session.draft.schema === 'bugu.sme.web-draft/v3' && !isAuthoredTiming(session.draft) && session.draft.stinger_overlay;
  if (overlay && (!Number.isSafeInteger(stingerTriggerFrame) || stingerTriggerFrame <= 0 || stingerTriggerFrame >= 1048576 || stingerTriggerFrame % 256 !== 0)) { setNotice('触发帧必须为小于 1048576 的正整数且 256 对齐。', 'warning'); return; }
  const ownerEpoch = sessionEpoch, routeBinding = routeAudition.fingerprint();
  const route = routeAudition.request();
  void startOperation('build', `/api/sessions/${encodeURIComponent(session.id)}/build`, { expectedRevision: session.revision, ...(overlay ? { triggerAtFrame: stingerTriggerFrame } : {}), ...(route ? { route } : {}) },
    () => ownerEpoch === sessionEpoch && routeBinding === routeAudition.fingerprint() && routeAudition.canBuild());
});
ui.draftAudition.addEventListener('click', () => {
  if (!session || ui.draftAudition.disabled || isBusy() || draftAuditionProblem()) return;
  const owner = draftAuditionOwner(), route = routeAudition.request();
  void startOperation('draft-audition', `/api/sessions/${encodeURIComponent(session.id)}/draft-audition`, {
    expectedRevision: session.revision, expectedDraftSha256: session.draft.draft_sha256,
    expectedPlanSha256: session.draft.plan_sha256, ...(session.draft.schema === 'bugu.sme.web-draft/v3' && isConstantTempoStinger(session.draft) ? { triggerAtFrame: stingerTriggerFrame } : route ? { route } : {}),
  }, () => ownsDraftAudition(owner) && !draftAuditionProblem());
});
element('check-stems').addEventListener('click', () => { void createFromStems('check-stems'); });
element('new-stem-project').addEventListener('click', () => { void showStemCreation(); });
element('stem-create-form').addEventListener('submit', event => { event.preventDefault(); void createFromStems(); });
element('cancel-stem-create').addEventListener('click', dismissStemCreation);
stemDialog.addEventListener('cancel', () => { stemBinding = null; stemModalEpoch++; stemSelectionEpoch++; renderStemCreation(); });
stemDialog.addEventListener('close', () => {
  if (stemProgrammaticCloses > 0) { stemProgrammaticCloses--; return; }
  if (!stemDialog.open) { stemBinding = null; stemModalEpoch++; stemSelectionEpoch++; renderStemCreation(); }
});
for (const id of ['stem-project-name', 'stem-profile', 'stem-bpm', ...Array.from({ length: 4 }, (_, index) => `stem-scene-${index + 1}`)]) {
  element(id).addEventListener(id === 'stem-profile' || id === 'stem-bpm' ? 'change' : 'input', stemSelectionChanged);
}
for (const slot of stemSlots()) {
  for (const suffix of ['name', 'license', 'file']) {
    element(`${slot.id}-${suffix}`).addEventListener(suffix === 'file' ? 'change' : 'input', stemSelectionChanged);
  }
  element(`${slot.id}-source`).addEventListener('change', () => {
    if (!stemTrayEditable()) { renderStemCreation(); return; }
    const source = stemTray.find(entry => entry.id === element<HTMLSelectElement>(`${slot.id}-source`).value);
    if (source && source.id === stemAssignments.get(slot.id)) return;
    if (source && stemRetry() && !source.recoveryOnly && source.license !== stemInput(`${slot.id}-license`).value) {
      stemError('此暂存条目的声明与原槽声明不同。原请求声明不会更改；请重新添加原文件为恢复条目后再明确分配。');
      renderStemCreation(); return;
    }
    if (source?.recoveryOnly && !stemRetry()) {
      stemError('恢复条目仅保留原映射与逐槽声明。若要重新分配或修改授权，请移除原始文件后重新添加并明确声明。');
      renderStemCreation(); return;
    }
    clearStemAssignment(slot.id);
    if (source) stemAssignments.set(slot.id, source.id);
    stemSelectionChanged();
  });
  element(`${slot.id}-clear`).addEventListener('click', () => {
    if (stemControlsBlocked()) return;
    clearStemAssignment(slot.id); stemSelectionChanged();
  });
}
element('stem-license-all').addEventListener('input', () => { clearStemBatchReview(); renderStemBatch(); });
element('stem-batch-mode').addEventListener('change', () => { clearStemBatchReview(); renderStemBatch(); });
element('stem-batch-ack').addEventListener('change', renderStemBatch);
element('preview-stem-batch').addEventListener('click', previewStemBatch);
element('apply-stem-batch').addEventListener('click', applyStemBatch);
element('cancel-stem-batch').addEventListener('click', () => { clearStemBatchReview(); renderStemBatch(); });
element('undo-stem-batch').addEventListener('click', undoStemBatch);
element('stem-tray-files').addEventListener('change', () => {
  const picker = stemInput('stem-tray-files');
  const files = Array.from(picker.files || []); picker.value = '';
  addStemTrayFiles(files);
});
element('clear-stem-tray').addEventListener('click', () => {
  if (!stemTrayEditable()) return;
  removeStemTraySources(new Set(stemTray.map(source => source.id))); stemSelectionChanged();
});
element('clear-stem-files').addEventListener('click', () => {
  if (stemControlsBlocked()) return;
  clearStemFiles(); renderStemCreation();
});
element('apply-stem-license').addEventListener('click', () => {
  if (stemControlsBlocked() || stemRetry()) return;
  const license = stemInput('stem-license-all').value;
  if (stemLicenseProblem(license)) { stemError('请先填写真实授权声明：不超过 1024 UTF-8 字节，无控制字符或首尾空格。'); return; }
  for (const source of stemTray) if (!source.recoveryOnly) source.license = license;
  for (const slot of stemSlots()) if (!slot.source?.recoveryOnly) stemInput(`${slot.id}-license`).value = license;
  stemSelectionChanged();
});
element('import-form').addEventListener('submit', event => { event.preventDefault(); void importProject(); });
element('import-file').addEventListener('change', () => { importSelectionEpoch++; });
element('import-name').addEventListener('input', () => { importSelectionEpoch++; });
element('export-project').addEventListener('click', () => {
  if (portableExportProblem() || isBusy() || exportLoading || !connected || !session || session.draft.schema !== 'bugu.sme.web-draft/v3') return;
  const binding = portableBinding();
  void startOperation('export', `/api/sessions/${encodeURIComponent(session.id)}/export`, {
    expectedRevision: session.revision, artifactId: session.artifact!.id,
    expectedSourceSha256: session.draft.draft_sha256, expectedPolicySha256: session.draft.policy_sha256,
  }, () => binding === portableBinding() && !portableExportProblem());
});
element('download-project').addEventListener('click', () => {
  if (!exportUrl || exportReadyBinding !== portableBinding() || portableExportProblem() || isBusy() || !connected) return;
  const link = node('a'); link.href = exportUrl; link.download = exportFilename; link.click();
});
element('inspect-build').addEventListener('click', () => {
  if (buildQualityProblem() || isBusy() || !connected || !session || session.draft.schema !== 'bugu.sme.web-draft/v3') return;
  const binding = qualityBinding();
  void startOperation('inspect-build', `/api/sessions/${encodeURIComponent(session.id)}/inspect-build`, {
    expectedRevision: session.revision, artifactId: session.artifact!.id,
    expectedSourceSha256: session.draft.draft_sha256, expectedPolicySha256: session.draft.policy_sha256,
  }, () => binding === qualityBinding() && !buildQualityProblem() && connected);
});
element('download-build-quality').addEventListener('click', () => {
  if (!qualityReport || qualityReadyBinding !== qualityBinding() || buildQualityProblem() || isBusy() || !connected) return;
  if (!qualityUrl) qualityUrl = URL.createObjectURL(new Blob([JSON.stringify(qualityReport, null, 2) + '\n'], { type: 'application/json' }));
  const link = node('a'); link.href = qualityUrl; link.download = `build-quality-r${session!.revision}.json`; link.click();
});
element('dismiss-build-quality').addEventListener('click', () => { invalidateBuildQuality(); render(); });
element('inspect-runtime').addEventListener('click', () => {
  const current = session;
  if (runtimeTimelineProblem() || isBusy() || !connected || !current || current.draft.schema !== 'bugu.sme.web-draft/v3') return;
  invalidateRuntimeTimeline();
  const binding = runtimeTimelineBinding();
  timelineAdmissionBinding = binding; render();
  void startOperation('inspect-runtime', `/api/sessions/${encodeURIComponent(current.id)}/inspect-runtime`, {
    expectedRevision: current.revision, artifactId: current.artifact!.id,
    expectedSourceSha256: current.draft.draft_sha256, expectedPolicySha256: current.draft.policy_sha256,
  }, () => timelineAdmissionBinding === binding && binding === runtimeTimelineBinding() && !runtimeTimelineProblem() && connected)
    .finally(() => { if (timelineAdmissionBinding === binding) timelineAdmissionBinding = null; render(); });
});
element('download-runtime-timeline').addEventListener('click', () => {
  if (!timelineReport || !runtimeTimelineCurrent(timelineReport, timelineReadyBinding) || isBusy()) return;
  if (!timelineJsonUrl) timelineJsonUrl = URL.createObjectURL(new Blob([JSON.stringify(timelineReport, null, 2) + '\n'], { type: 'application/json' }));
  const link = node('a'); link.href = timelineJsonUrl; link.download = `runtime-timeline-r${session!.revision}.json`; link.click();
});
element('load-runtime-wav').addEventListener('click', () => {
  const report = timelineReport, binding = timelineReadyBinding;
  if (!report || !runtimeTimelineCurrent(report, binding) || isBusy() || audioLoading || runtimeTimelineAudioCurrent(report, binding)) return;
  const promise = loadAudio(session!.artifact!, () => runtimeTimelineCurrent(report, binding));
  const controller = audioRequest; timelineAudioRequest = controller;
  void promise.finally(() => { if (timelineAudioRequest === controller) timelineAudioRequest = null; render(); });
});
element('download-runtime-wav').addEventListener('click', () => {
  if (!timelineReport || !runtimeTimelineAudioCurrent(timelineReport, timelineReadyBinding) || isBusy() || !audioUrl) return;
  const link = node('a'); link.href = audioUrl; link.download = `runtime-wav-r${session!.revision}.wav`; link.click();
});
element('dismiss-runtime-timeline').addEventListener('click', () => { invalidateRuntimeTimeline(); render(); });

element('export-runtime').addEventListener('click', () => {
  if (runtimeExportProblem() || isBusy() || runtimeExportLoading || !connected || !session || session.draft.schema !== 'bugu.sme.web-draft/v3') return;
  const binding = runtimeBinding();
  void startOperation('runtime-export', `/api/sessions/${encodeURIComponent(session.id)}/export-runtime`, {
    expectedRevision: session.revision, artifactId: session.artifact!.id,
    expectedSourceSha256: session.draft.draft_sha256, expectedPolicySha256: session.draft.policy_sha256,
  }, () => binding === runtimeBinding() && !runtimeExportProblem());
});
element('download-runtime').addEventListener('click', () => {
  if (!runtimeExportUrl || runtimeExportReadyBinding !== runtimeBinding() || runtimeExportProblem() || isBusy() || !connected) return;
  const link = node('a'); link.href = runtimeExportUrl; link.download = runtimeExportFilename; link.click();
});
element('dismiss-runtime').addEventListener('click', () => {
  runtimeExportEpoch++;
  if (pending?.kind === 'runtime-export') runtimeExportBindings.delete(pending);
  clearRuntimeExport(); render();
});
element('stinger-media-replace-project').addEventListener('click', showReplace);
element('stinger-media-replace-form').addEventListener('submit', event => { event.preventDefault(); void submitReplace(); });
for (const id of ['stinger-media-replace-name']) element(id).addEventListener('input', invalidateReplaceSelection);
for (const id of ['stinger-media-replace-file']) element(id).addEventListener('change', invalidateReplaceSelection);
for (const id of ['stinger-media-replace-rights', 'stinger-media-replace-ack']) element(id).addEventListener('change', () => { replaceSelectionEpoch++; });
element('stinger-media-replace-cancel').addEventListener('click', dismissReplace);
element('stinger-media-replace-retry-file').addEventListener('change', () => { void restoreReplaceUpload(); });
replaceDialog.addEventListener('cancel', () => { invalidateReplaceSelection(); replaceBinding = null; });
replaceDialog.addEventListener('close', () => { if (replaceDialog.open) return; invalidateReplaceSelection(); replaceBinding = null; element<HTMLInputElement>('stinger-media-replace-file').value = ''; render(); });
element('stinger-sidechain-project').addEventListener('click', showSidechain);
element('stinger-sidechain-form').addEventListener('submit', event => { event.preventDefault(); submitSidechain(); });
for (const id of ['stinger-sidechain-name','stinger-sidechain-gain']) element(id).addEventListener('input', () => { element<HTMLInputElement>('stinger-sidechain-ack').checked = false; });
element('stinger-sidechain-enabled').addEventListener('change', () => { element<HTMLInputElement>('stinger-sidechain-ack').checked = false; });
element('stinger-sidechain-cancel').addEventListener('click', dismissSidechain);
sidechainDialog.addEventListener('cancel', () => { sidechainBinding = null; });
sidechainDialog.addEventListener('close', () => { sidechainBinding = null; render(); });
element('stinger-attach-project').addEventListener('click', showAttach);
element('stinger-attach-form').addEventListener('submit', event => { event.preventDefault(); void submitAttach(); });
for (const id of ['stinger-attach-name', 'stinger-attach-id']) element(id).addEventListener('input', invalidateAttachSelection);
for (const id of ['stinger-attach-file', 'stinger-attach-sync']) element(id).addEventListener('change', invalidateAttachSelection);
for (const id of ['stinger-attach-rights', 'stinger-attach-ack']) element(id).addEventListener('change', () => { attachSelectionEpoch++; });
element('stinger-attach-cancel').addEventListener('click', dismissAttach);
element('stinger-attach-retry-file').addEventListener('change', () => { void restoreAttachUpload(); });
attachDialog.addEventListener('cancel', () => { invalidateAttachSelection(); attachBinding = null; });
attachDialog.addEventListener('close', () => { if (attachDialog.open) return; invalidateAttachSelection(); attachBinding = null; element<HTMLInputElement>('stinger-attach-file').value = ''; render(); });
element('media-update-retry-file').addEventListener('change', () => { void restoreMediaUpload(); });
element('media-update-project').addEventListener('click', showMedia);
element('media-update-form').addEventListener('submit', event => { event.preventDefault(); void submitMedia(); });
for (const id of ['media-update-name', 'media-update-license']) element(id).addEventListener('input', invalidateMediaSelection);
for (const id of ['media-update-sound', 'media-update-file']) element(id).addEventListener('change', () => { if (id === 'media-update-file') { mediaPreparedFile = null; element<HTMLInputElement>('media-update-file').required = true; } invalidateMediaSelection(); mediaTargetDetails(); });
element('media-update-cancel').addEventListener('click', dismissMedia);
mediaDialog.addEventListener('cancel', () => { mediaPreparedFile = null; invalidateMediaSelection(); mediaBinding = null; });
mediaDialog.addEventListener('close', () => { if (mediaDialog.open) return; mediaPreparedFile = null; invalidateMediaSelection(); mediaBinding = null; render(); });
element('media-update-prepare').addEventListener('click', () => { if (pending || isBusy()) return; element('open-wav-preparation').click(); });
element('stem-tray-prepare').addEventListener('click', () => { if (!stemTrayEditable() || pending) return; element('open-wav-preparation').click(); });
element('checkpoint-project').addEventListener('click', showCheckpoint);
element('checkpoint-form').addEventListener('submit', event => { event.preventDefault(); submitCheckpoint(); });
element('checkpoint-name').addEventListener('input', () => { element<HTMLInputElement>('checkpoint-ack').checked = false; });
element('cancel-checkpoint').addEventListener('click', dismissCheckpoint);
checkpointDialog.addEventListener('cancel', () => { checkpointBinding = null; });
checkpointDialog.addEventListener('close', () => { checkpointBinding = null; render(); });
ui.save.addEventListener('click', showSave);
ui.saveForm.addEventListener('submit', event => {
  event.preventDefault();
  if (!session || isBusy()) return;
  const name = ui.saveName.value; const problem = nameError(name);
  if (problem) { element('save-error').textContent = problem; element('save-error').hidden = false; return; }
  ui.saveDialog.close();
  void startOperation('save-as', `/api/sessions/${encodeURIComponent(session.id)}/save-as`, { expectedRevision: session.revision, name });
});
element('cancel-save').addEventListener('click', () => ui.saveDialog.close());
ui.createForm.addEventListener('submit', event => {
  event.preventDefault();
  if (isBusy() || !ui.createDialog.open || createBinding === null) return;
  if (createBinding !== sessionEpoch) { createError('当前工作副本已变化。请取消并重新打开新建窗口，确认后再创建。'); return; }
  const name = ui.createName.value; const problem = nameError(name);
  if (problem) { createError(problem); return; }
  const recipeId = ui.recipes.value;
  if (!bootstrap?.recipes.some(recipe => recipe.id === recipeId)) { createError('请选择当前已注册的配方。'); return; }
  const profile = ui.createProfile.value;
  if (!allowedCreateProfile(profile)) { createError('此项目类型当前不可用，请明确选择受支持的类型。'); return; }
  const submittedEpoch = createBinding;
  // Consume this opening before any async work: repeated Enter/click, a queued
  // submit after Cancel, and a dismissed form can never create twice.
  dismissCreate();
  void startOperation('create', '/api/projects/create', { recipeId, name, ...(profile === 'recipe' ? {} : { profile }) }, () => {
    if (submittedEpoch === sessionEpoch && allowedCreateProfile(profile) && bootstrap?.recipes.some(recipe => recipe.id === recipeId)) return true;
    setNotice('工作副本或创建选项已变化，未发送创建请求。请重新打开新建窗口确认。', 'warning'); return false;
  });
});
element('cancel-create').addEventListener('click', dismissCreate);
ui.createDialog.addEventListener('cancel', () => { createBinding = null; renderCreateControls(); });
ui.createDialog.addEventListener('close', () => { if (!ui.createDialog.open) { createBinding = null; renderCreateControls(); } });
for (const control of [ui.createProfile, ui.recipes]) control.addEventListener('change', () => { element('create-error').hidden = true; renderCreateControls(); });
ui.cancelOp.addEventListener('click', () => { void cancelOperation(); });
ui.retry.addEventListener('click', () => {
  if (!pending || polling) return;
  ui.notice.hidden = true; pending.uncertain = false; savePending(); render();
  if (pending.operationId) void pollPending(); else void submitPending();
});
element('dismiss-notice').addEventListener('click', () => { ui.notice.hidden = true; });
ui.stop.addEventListener('click', () => { ui.audio.pause(); if (ui.audio.readyState > 0) ui.audio.currentTime = 0; renderAudio(); });
for (const type of ['timeupdate', 'loadedmetadata', 'durationchange', 'pause', 'ended']) ui.audio.addEventListener(type, () => {
  if (type === 'pause' || type === 'ended') ui.audioArt.classList.remove('playing'); renderAudio(); renderRuntimeTimeline();
});
ui.audio.addEventListener('play', () => {
  mediaCatalog?.stopPlayback();
  if(anyLiveActive()){ui.audio.pause();stopAllLive();render();return;}
  if (!isAudioCurrent()) { ui.audio.pause(); return; }
  ui.audioArt.classList.add('playing'); renderAudio();
});
ui.audio.addEventListener('playing', () => {
  if (isAudioCurrent() && renderedArtifact && playedArtifactId !== renderedArtifact.id) {
    playedArtifactId = renderedArtifact.id;
    log('浏览器已开始播放当前构建 WAV。', 'wav_playing');
  }
});
ui.audio.addEventListener('error', () => {
  if (!audioUrl || !ui.audio.getAttribute('src') || !ui.audio.error) return;
  audioError = `浏览器无法播放此 WAV${ui.audio.error ? `（媒体错误 ${ui.audio.error.code}）` : ''}。`;
  setNotice(audioError, 'error'); log(audioError, 'media_error', 'error'); renderAudio();
});
window.addEventListener('beforeunload', event => { if (isDirty() || pending || anyLiveActive() || stemPreparing || (stemDialog.open && (stemTray.length > 0 || stemSlots().some(slot => slot.file)))) { event.preventDefault(); event.returnValue = ''; } });
document.addEventListener('keydown', event => {
  const target = event.target as HTMLElement | null;
  if (target?.closest('input,textarea,select,[contenteditable=true]') || ui.saveDialog.open || sidechainDialog.open || checkpointDialog.open || replaceDialog.open || attachDialog.open || mediaDialog.open || ui.confirm.open || ui.createDialog.open || stemDialog.open || wavPreparation?.isOpen()) return;
  if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 'z') {
    event.preventDefault(); const button = event.shiftKey ? ui.redo : ui.undo; if (!button.disabled) button.click();
  } else if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 's') { event.preventDefault(); showSave(); }
  else if (event.key === 'Escape' && !isBusy()) { selected = []; render(); }
});
window.addEventListener('popstate', () => { invalidateRuntimeTimeline(); render(); clearInitialStateForm?.(); if (initialStateFormInvalidated) { renderScenes(); render(); } if (replaceDialog.open) dismissReplace(); if (attachDialog.open) dismissAttach(); if (mediaDialog.open) dismissMedia(); if (stemDialog.open) dismissStemCreation(); });
window.addEventListener('pagehide', () => { clearInitialStateForm?.(); mediaPreparedFile = null; if (replaceDialog.open) dismissReplace(); if (attachDialog.open) dismissAttach(); if (mediaDialog.open) dismissMedia(); invalidateBuildQuality(); invalidateRuntimeTimeline(); runtimeExportEpoch++; clearStemFiles(); if (pending) { stemPayloads.delete(pending); replacePayloads.delete(pending); attachPayloads.delete(pending); } dismissStemCreation(); importSelectionEpoch++; draftAuditionEpoch++; clearPortableExport(); clearRuntimeExport(); draftAudioBinding = null; invalidateAudio(true); });
window.addEventListener('pageshow', event => { if (initialStateFormInvalidated) { renderScenes(); render(); } if (event.persisted && !anyLiveActive() && session?.artifact && !isDraftAudio(session.artifact)) void loadAudio(session.artifact); });
async function refreshAfterLiveClosure(identity: Pick<LiveIdentity,'sessionId'|'revision'>): Promise<void> {
  const epoch = sessionEpoch;
  // A completed Live owner never selects a session or loads an offline WAV.
  // Refresh only the current matching authority to retire its old lock flag.
  if (session?.id === identity.sessionId && session.revision === identity.revision && session.locked) {
    try {
      const current = await api<SessionSnapshot>(`/api/sessions/${encodeURIComponent(identity.sessionId)}`);
      if (current.id !== identity.sessionId) throw new Error('工作副本身份不一致，未切换当前项目。');
      if (epoch === sessionEpoch && session?.id === identity.sessionId && session.revision === identity.revision && !anyLiveActive()) setSession(current);
    } catch (error) { setNotice(`实时关闭已确认，但工作副本状态尚未刷新：${errorText(error)}`, 'warning'); }
  }
  await refreshRecovery(); render();
}
function restoreLiveOperation(result: OperationSnapshot): boolean {
  if(result.kind==='graph-edge-live'){
    if(anyLiveActive())return graphLive?.identity?.operationId===result.id;
    const b=result.graphLive;if(!result.sessionId||!b||b.schema!=='bugu.sme.graph-edge-live-operation/v1')return false;
    return ensureGraphLive().restore({schema:'bugu.sme.browser-graph-edge-live-owner/v1',sessionId:result.sessionId,revision:b.revision,artifactId:b.artifactId,instanceId:b.instanceId,requestId:b.requestId,operationId:result.id,streamIssued:b.consumedAt!==null,edgeId:b.edgeId,commandRequestId:b.command?.requestId||null},token);
  }
  if (anyLiveActive()) return live.identity?.operationId === result.id;
  const binding = result.live;
  if (result.kind !== 'initial-live' || !result.sessionId || !binding || binding.schema !== 'bugu.sme.initial-live-operation/v1') return false;
  return live.restore({ schema: 'bugu.sme.browser-live-owner/v1', sessionId: result.sessionId, revision: binding.revision,
    artifactId: binding.artifactId, instanceId: binding.instanceId, requestId: binding.requestId, operationId: result.id,
    streamIssued: binding.consumedAt !== null }, token);
}
async function initialize(): Promise<void> {
  const savedGraphLive=readStorage(STORAGE.graphLive);
  if(savedGraphLive&&!anyLiveActive()){try{if(!ensureGraphLive().restore(JSON.parse(savedGraphLive),token))throw new Error('单转场身份无效');}catch{setNotice('上次单转场实时身份无法读取；请核对服务回执，不会自动播放。','warning');}}
  const savedLive = readStorage(STORAGE.live);
  if (savedLive && !anyLiveActive()) {
    try { if (!live.restore(JSON.parse(savedLive), token)) throw new Error('实时身份记录无效'); }
    catch { setNotice('上次实时操作身份无法读取。请核对服务恢复区域，不会自动播放。', 'warning'); }
  }
  sessionEpoch++; draftAudioBinding = null; routeAudition.reset(); invalidateAudio(true);
  if (!token) { setNotice('请使用本地服务启动时给出的完整地址打开编辑器。此页缺少访问凭证，不能读取或修改项目。', 'error'); render(); return; }
  loading = true; render();
  try {
    bootstrap = await api<Bootstrap>('/api/bootstrap'); refreshProjectChoices();
    await refreshRecovery();
    const sessionId = readStorage(STORAGE.session);
    if (sessionId) {
      try { setSession(await api<SessionSnapshot>(`/api/sessions/${encodeURIComponent(sessionId)}`)); log('已恢复上次工作副本。', 'session_restored'); }
      catch (error) {
        // Only this read-only lookup can retire a browser pointer. A generic
        // endpoint 404, network failure, denial or uncertain operation is not
        // evidence that either the session or its disk recovery has disappeared.
        const sessionEndpoint = /^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$/.test(sessionId);
        const missing = error instanceof ApiError && error.status === 404 && sessionEndpoint && error.code === 'not_found' && error.message === 'Unknown session.';
        const canRetirePointer = missing && !readStorage(STORAGE.pending) && !recoveryUnavailable && recovery !== null && !recovery.active && recovery.warnings.length === 0 && recovery.diskRecovery?.status !== 'blocked' && !recovery.sessions.some(value => value.id === sessionId);
        if (canRetirePointer) {
          store(STORAGE.session, null);
          const next = recovery?.diskRecovery?.candidates.length ? '请在恢复区域明确选择要恢复的工作副本。' : '可重新打开已注册项目；未另存草稿需从原工作目录显式恢复。';
          setNotice(`旧页面记住的工作副本不在当前服务中。${next}`, 'warning');
          log('当前服务明确返回工作副本不存在，已清除本页的过期引用；未删除磁盘项目、恢复记录或请求。', 'session_pointer_expired', 'warning');
        } else {
          setNotice(`暂无法确认上次工作副本：${errorText(error)}。已保留本页引用，请先核对恢复区域与待确认操作。`, 'warning');
          log(errorText(error), 'restore_unconfirmed', 'warning');
        }
      }
    }
    const stored = readStorage(STORAGE.pending);
    if (stored) {
      try {
        const saved = JSON.parse(stored) as Pending;
        if (!saved || typeof saved.requestId !== 'string' || typeof saved.path !== 'string' || !saved.path.startsWith('/api/') || !Object.hasOwn(OP_NAMES, saved.kind) || ['prepare-wav', 'restore-preparation'].includes(saved.kind) || !saved.body || typeof saved.body !== 'object') throw new Error('无效操作记录');
        pending = saved;
      } catch { store(STORAGE.pending, null); setNotice('上次操作记录无法读取。请先核对项目列表及已另存分支，不要重复提交未知结果的另存操作。', 'warning'); }
    }
    if (!pending && !anyLiveActive() && session?.locked && session.operationId) {
      pending = { kind: 'command', requestId: '', path: '', body: {}, operationId: session.operationId, phase: 'preparing', cancellable: false, cancelRequested: false, uncertain: false };
    }
    loading = false; render();
    if (pending?.operationId) { timelineRefreshBindings.set(pending, runtimeTimelineAuthorityBinding()); await pollPending(); }
    else if (pending) {
      pending.uncertain = true; savePending();
      const resumable = canResubmitPending(pending, recoveryUnavailable ? null : recovery?.instanceId || null);
      setNotice(isStemUpload(pending) && resumable ? '上次音源请求结果尚未确认。WAV 未保存在浏览器中；请打开「从自己的 WAV 新建」逐槽重新选择同一批 WAV 后恢复，或核对原服务输出与回执。' : pending.kind === 'import' && resumable ? '上次导入结果尚未确认。ZIP 未保存在浏览器中；请重新选择同一 ZIP 后点击导入，或核对原服务输出与回执。' : resumable ? '上次请求的结果尚未确认。点击重新检查，使用同一标识恢复操作。' : '上次请求来自不同或未确认的服务实例，已阻止重发并保留请求记录。请核对原工作目录的输出与回执，不要重复发布。', 'warning', resumable); render();
    }
    else if (!anyLiveActive() && session?.artifact && !isDraftAudio(session.artifact)) await loadAudio(session.artifact);
  } catch (error) {
    connected = false; setNotice(`无法连接本地工作区：${errorText(error)}。确认服务仍在运行后刷新此页。`, 'error'); log(errorText(error), 'connection_failed', 'error');
  } finally { loading = false; render(); }
}
void initialize();

livePlay.addEventListener('click', () => { if(!session||livePlay.disabled)return; mediaCatalog?.stopPlayback(); ui.audio.pause(); if(recoveryUnavailable||!recovery?.instanceId||!session.artifact)return; const promise=live.play(`/api/sessions/${encodeURIComponent(session.id)}/live`,token,session.revision,{instanceId:recovery.instanceId,requestId:requestId(),artifactId:session.artifact.id});render();void promise.finally(()=>render()); });
liveStop.addEventListener('click',()=>{stopAllLive();render();});
liveRecheck.addEventListener('click',()=>{if(live.canRecheck)void live.recheck(recoveryUnavailable?null:recovery?.instanceId||null);});
window.addEventListener('pagehide',()=>{mediaCatalog?.destroy();mediaCatalog=null;stopAllLive();sourceWaveform?.destroy();sourceWaveform=null;});
window.addEventListener('pageshow',()=>render());

element('graph-live-play').addEventListener('click',()=>{
 const button=element<HTMLButtonElement>('graph-live-play');if(button.disabled||!session?.artifact||recoveryUnavailable||!recovery?.instanceId)return;
 const edgeId=element<HTMLSelectElement>('graph-live-edge').value;if(!graphLiveEdges().some(e=>e.id===edgeId))return;
 mediaCatalog?.stopPlayback();ui.audio.pause();const task=ensureGraphLive().play(`/api/sessions/${encodeURIComponent(session.id)}/graph-edge-live`,token,session.revision,{instanceId:recovery.instanceId,requestId:requestId(),artifactId:session.artifact.id,edgeId});render();void task.finally(()=>render());
});
element('graph-live-transition').addEventListener('click',()=>{if(graphLive?.canTransition)void graphLive.transition().finally(()=>render());});
element('graph-live-stop').addEventListener('click',()=>{graphLive?.stop();render();});
element('graph-live-recheck').addEventListener('click',()=>{void graphLive?.recheck(recoveryUnavailable?null:recovery?.instanceId||null);});

function invalidateAuthoredInitSource():void {
 authoredInitReadEpoch++;if(authoredInitSource){element<HTMLInputElement>('authored-init-source-sha').value='';element<HTMLInputElement>('authored-init-policy-sha').value='';}authoredInitSource=null;element<HTMLInputElement>('authored-init-ack').checked=false;element('authored-init-source').textContent='来源选择已改变，请重新核对或明确输入新 SHA。';
}
for(const id of ['project-select','authored-init-policy'])element(id).addEventListener('input',invalidateAuthoredInitSource);
element('authored-init-read').addEventListener('click',async()=>{
 if(authoredInitReading||isBusy()||!recovery?.instanceId||bootstrap?.capabilities.authoredTimingInitV1!==true)return;
 const projectId=element<HTMLSelectElement>('project-select').value,policyPath=element<HTMLInputElement>('authored-init-policy').value,instanceId=recovery.instanceId,epoch=sessionEpoch;
 if(!bootstrap.projects.some(p=>p.id===projectId)||!policyPath||policyPath.startsWith('/')||policyPath.includes('\\')||policyPath.split('/').some(x=>!x||x==='.'||x==='..')){element('authored-init-error').textContent='请选择已注册项目与安全相对策略路径。';return;}
 invalidateAuthoredInitSource();const attempt=authoredInitReadEpoch;authoredInitReading=true;render();
 const owns=()=>attempt===authoredInitReadEpoch&&epoch===sessionEpoch&&recovery?.instanceId===instanceId&&element<HTMLSelectElement>('project-select').value===projectId&&element<HTMLInputElement>('authored-init-policy').value===policyPath;
 try{
  const response=await fetch(`/api/projects/${encodeURIComponent(projectId)}/authored-init-source`,{method:'GET',mode:'same-origin',credentials:'same-origin',cache:'no-store',headers:{'X-Bugu-Token':token,'X-Bugu-Authored-Policy-Path':encodeURIComponent(policyPath)}});
  if(!response.ok)throw new Error('原始项目或策略来源不可读取；未创建副本。');const v=await response.json();
  if(!owns())return;
  const keys=['schema','instanceId','projectId','policyPath','projectSha256','policySha256'];
  if(!v||typeof v!=='object'||Array.isArray(v)||Object.keys(v).length!==keys.length||!keys.every(k=>Object.hasOwn(v,k))||v.schema!=='bugu.sme.authored-init-source/v1'||v.instanceId!==instanceId||v.projectId!==projectId||v.policyPath!==policyPath||![v.projectSha256,v.policySha256].every(h=>typeof h==='string'&&/^[0-9a-f]{64}$/.test(h)))throw new Error('来源响应身份不匹配，未接受哈希。');
  authoredInitSource=v;element<HTMLInputElement>('authored-init-source-sha').value=v.projectSha256;element<HTMLInputElement>('authored-init-policy-sha').value=v.policySha256;
  element('authored-init-source').textContent=`已只读核对项目 ${projectId} / ${policyPath}。原目录不写；确认后创建修订1、代数0、空历史副本。提交时服务将重新检查来源。`;element('authored-init-error').textContent='';
 }catch(error){if(owns())element('authored-init-error').textContent=errorText(error);}finally{authoredInitReading=false;render();}
});
element('authored-init-submit').addEventListener('click',()=>{
 if(authoredInitReading||isBusy()||!connected||bootstrap?.capabilities.authoredTimingInitV1!==true||!recovery?.instanceId)return;
 const project=element<HTMLSelectElement>('project-select').value,name=element<HTMLInputElement>('authored-init-name').value,policyPath=element<HTMLInputElement>('authored-init-policy').value,expectedProjectSha256=element<HTMLInputElement>('authored-init-source-sha').value,expectedPolicySha256=element<HTMLInputElement>('authored-init-policy-sha').value;
 const error=(authoredInitSource&&(authoredInitSource.instanceId!==recovery.instanceId||authoredInitSource.projectId!==project||authoredInitSource.policyPath!==policyPath||authoredInitSource.projectSha256!==expectedProjectSha256||authoredInitSource.policySha256!==expectedPolicySha256)?'已核对来源已变化，请重新读取来源。':null)||nameError(name)||(!bootstrap.projects.some(p=>p.id===project)?'请选择已注册原始项目。':null)||(!policyPath||policyPath.startsWith('/')||policyPath.includes('\\')||policyPath.split('/').some(x=>!x||x==='.'||x==='..')?'请输入安全策略相对路径。':null)||(![expectedProjectSha256,expectedPolicySha256].every(x=>/^[0-9a-f]{64}$/.test(x))?'请提供实际原始文件的 SHA256。':null)||(!element<HTMLInputElement>('authored-init-ack').checked?'请明确确认新副本空历史。':null);
 element('authored-init-error').textContent=error||'';if(error)return;const epoch=sessionEpoch;
 void startOperation('authored-init',`/api/projects/${encodeURIComponent(project)}/authored-init`,{instanceId:recovery.instanceId,name,policyPath,expectedProjectSha256,expectedPolicySha256,acknowledgeNewHistory:true},()=>sessionEpoch===epoch&&element<HTMLSelectElement>('project-select').value===project);
});
