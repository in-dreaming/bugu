import {isExitCueMusicProfile, exitCueTickToMusic, musicToExitCueTick, proposeMusicGridExitCue, exitCueMusicGridLines} from './exit_cue_music_grid.ts';
import type { SessionSnapshot, SetExitCueCommand } from '../contracts.ts';

/** Original source coordinates only. Cue proposals require a separate bound command. */
export interface SourceWaveform {
  schema: 'bugu.sme.source-waveform/v1';
  sessionId: string; revision: number; draftSha256: string;
  layerId: string; soundId: string; relativePath: string;
  fileSha256: string; fileBytes: number;
  sampleRate: number; channels: number; frames: number;
  sampleFormat: 'pcm_u8' | 'pcm_s16le' | 'pcm_s24le' | 'pcm_s32le' | 'float32le';
  bucketFrames: number; peaks: { min: number; max: number }[];
}
export interface SourceWaveformBinding {
  sessionId: string; revision: number; draftSha256: string;
  layerId: string; soundId: string; relativePath: string;
}
export interface SourceWaveformModel {
  session: SessionSnapshot | null; token: string; disabled: boolean;
  exitCueEditable?: boolean;
  applyExitCue?: (command: SetExitCueCommand, binding: { sessionId: string; revision: number }) => void | Promise<void>;
  /** Test seam. Production uses the browser's same-origin fetch. */
  fetch?: typeof fetch;
}
export interface SourceWaveformHandle { update(model: SourceWaveformModel): void; destroy(): void }
export interface SourceWaveformLayer { key: string; label: string; layerId: string; soundId: string; relativePath: string }
export const SOURCE_WAVEFORM = Object.freeze({
  maxBuckets: 1024, maxFileBytes: 20 * 1024 * 1024, maxResponseBytes: 256 * 1024,
  width: 1000, left: 112, right: 976, top: 24, bottom: 172, height: 242,
});
const HASH = /^[a-f0-9]{64}$/;
const MAX_FLOAT32 = 3.4028234663852886e38;
const SAMPLE_BYTES: Record<SourceWaveform['sampleFormat'], number> = { pcm_u8: 1, pcm_s16le: 2, pcm_s24le: 3, pcm_s32le: 4, float32le: 4 };
const own = (value: object, key: string): boolean => Object.prototype.hasOwnProperty.call(value, key);
const record = (value: unknown): value is Record<string, unknown> => typeof value === 'object' && value !== null && !Array.isArray(value);
const integer = (value: unknown, min: number, max: number): value is number => Number.isSafeInteger(value) && (value as number) >= min && (value as number) <= max;
const textId = (value: unknown): value is string => typeof value === 'string' && value.length > 0 && value.length <= 4096 && !/[\u0000-\u001f\u007f]/.test(value);
const relativePath = (value: unknown): value is string => textId(value) && !/[\\:]/.test(value) && value.split('/').every(part => part !== '' && part !== '.' && part !== '..');

export interface SourceExitCue { state: string; segment: string; cue: string; tick: number; frame: number }
export interface SourceExitCueProposal { sourceFrame: number; tick: number; frame: number; deltaFrames: number }
/** Fail closed unless native timing and the unique selected source agree. This never upgrades a draft. */
export function sourceExitCue(session: SessionSnapshot | null, waveform: SourceWaveform | null): SourceExitCue | null {
  if (!session || !waveform || session.draft.schema !== 'bugu.sme.web-draft/v3') return null;
  const draft = session.draft, timing = draft.cue_timing;
  if (session.id !== waveform.sessionId || session.revision !== waveform.revision || draft.draft_sha256 !== waveform.draftSha256
    || draft.fixed_meter!==undefined || draft.fixed_meter_edit!==undefined || !HASH.test(draft.policy_sha256) || waveform.sampleRate !== 48000 || !record(timing)
    || timing.schema !== 'bugu.sme.exit-cue-timing/v1' || timing.sample_rate !== 48000 || timing.ppq !== 960 || timing.bpm !== 120
    || timing.frames_per_tick !== 25 || timing.min_tick !== 2880 || timing.max_tick !== 4608 || !Array.isArray(timing.states)
    || timing.states.length !== draft.states.length || draft.states.length < 2 || draft.states.length > 8) return null;
  if (Object.keys(timing).length !== 8) return null;
  const seen = new Set<string>(), segments = new Set<string>(), cues = new Set<string>();
  for (const cue of timing.states) {
    if (!record(cue) || Object.keys(cue).length !== 5 || !textId(cue.state) || !textId(cue.segment) || !textId(cue.cue)
      || seen.has(cue.state) || segments.has(cue.segment) || cues.has(cue.cue)
      || !integer(cue.tick, 2880, 4608) || cue.frame !== cue.tick * 25
      || draft.states.filter(state => state.id === cue.state && state.segment_id === cue.segment).length !== 1) return null;
    seen.add(cue.state); segments.add(cue.segment); cues.add(cue.cue);
  }
  const owners = draft.states.filter(state => state.layers.some(layer => layer.id === waveform.layerId));
  if (owners.length !== 1) return null;
  const state = owners[0], layers = state.layers.filter(layer => layer.id === waveform.layerId);
  if (layers.length !== 1 || layers[0].sound_id !== waveform.soundId || layers[0].path !== waveform.relativePath) return null;
  const cue = timing.states.find(item => item.state === state.id);
  return cue ? { state: cue.state, segment: cue.segment, cue: cue.cue, tick: cue.tick, frame: cue.frame } : null;
}
/** Integer nearest-tick projection; out-of-range points are rejected, never clamped. */
export function proposeSourceExitCue(frame: number, sourceFrames: number): SourceExitCueProposal {
  if (!integer(sourceFrames, 1, SOURCE_WAVEFORM.maxFileBytes) || !integer(frame, 0, sourceFrames)) throw new Error('请选择源范围内的整数样本。');
  const tick = Math.floor((frame + 12) / 25), snapped = tick * 25;
  if (tick < 2880 || tick > 4608) throw new Error(`候选 ${tick} tick 超出允许范围 2880–4608 tick；不会夹取到边界。`);
  if (snapped > sourceFrames) throw new Error('吸附后的 Cue 超出当前源长度；不会夹取到边界。');
  return { sourceFrame: frame, tick, frame: snapped, deltaFrames: snapped - frame };
}

/** Validate the complete response before rendering any peaks or source metadata. */
export function validateSourceWaveform(value: unknown, binding: SourceWaveformBinding): SourceWaveform {
  const fail = (): never => { throw new Error('源波形响应无效或已过期；未显示未经验证的波形。'); };
  const keys = ['schema', 'sessionId', 'revision', 'draftSha256', 'layerId', 'soundId', 'relativePath', 'fileSha256', 'fileBytes', 'sampleRate', 'channels', 'frames', 'sampleFormat', 'bucketFrames', 'peaks'];
  if (!record(value) || Object.keys(value).length !== keys.length || keys.some(key => !own(value, key))) return fail();
  if (value.schema !== 'bugu.sme.source-waveform/v1' || !textId(value.sessionId) || !integer(value.revision, 0, Number.MAX_SAFE_INTEGER)
    || typeof value.draftSha256 !== 'string' || !HASH.test(value.draftSha256) || !textId(value.layerId) || !textId(value.soundId) || !relativePath(value.relativePath)
    || typeof value.fileSha256 !== 'string' || !HASH.test(value.fileSha256)) return fail();
  for (const key of ['sessionId', 'revision', 'draftSha256', 'layerId', 'soundId', 'relativePath'] as const) if (value[key] !== binding[key]) return fail();
  if (!integer(value.fileBytes, 44, SOURCE_WAVEFORM.maxFileBytes) || !integer(value.sampleRate, 8000, 192000)
    || !integer(value.channels, 1, 2) || !integer(value.frames, 1, SOURCE_WAVEFORM.maxFileBytes)
    || typeof value.sampleFormat !== 'string' || !own(SAMPLE_BYTES, value.sampleFormat)) return fail();
  const format = value.sampleFormat as SourceWaveform['sampleFormat'];
  if (value.frames * value.channels * SAMPLE_BYTES[format] > value.fileBytes - 44
    || !integer(value.bucketFrames, 1, value.frames) || value.bucketFrames !== Math.ceil(value.frames / SOURCE_WAVEFORM.maxBuckets)
    || !Array.isArray(value.peaks) || value.peaks.length !== Math.ceil(value.frames / value.bucketFrames) || value.peaks.length > SOURCE_WAVEFORM.maxBuckets) return fail();
  const peakLimit = format === 'float32le' ? MAX_FLOAT32 : 1;
  const peaks: SourceWaveform['peaks'] = [];
  for (const peak of value.peaks) {
    if (!record(peak) || Object.keys(peak).length !== 2 || !own(peak, 'min') || !own(peak, 'max')
      || typeof peak.min !== 'number' || typeof peak.max !== 'number' || !Number.isFinite(peak.min) || !Number.isFinite(peak.max)
      || Math.abs(peak.min) > peakLimit || Math.abs(peak.max) > peakLimit || peak.min > peak.max
      || (format !== 'float32le' && peak.max >= 1)) return fail();
    peaks.push({ min: peak.min, max: peak.max });
  }
  // Copy only validated fields so caller-owned data cannot later change the display.
  return { schema: 'bugu.sme.source-waveform/v1', ...binding, fileSha256: value.fileSha256, fileBytes: value.fileBytes,
    sampleRate: value.sampleRate, channels: value.channels, frames: value.frames, sampleFormat: format, bucketFrames: value.bucketFrames, peaks };
}

export function sourceWaveformLayers(session: SessionSnapshot | null): SourceWaveformLayer[] {
  if (!session || (session.draft.schema==='bugu.sme.web-draft/v3'&&(session.draft.fixed_meter!==undefined||session.draft.fixed_meter_edit!==undefined))) return [];
  const draft = session.draft;
  const groups = draft.schema === 'bugu.sme.web-draft/v3' ? draft.states : draft.scenes;
  const result: SourceWaveformLayer[] = [];
  for (const group of groups) for (const layer of group.layers) {
    if (!textId(layer.id) || !textId(layer.sound_id) || !relativePath(layer.path)) continue;
    result.push({ key: JSON.stringify([group.id, layer.id]), label: `${group.name || group.id} / ${layer.name || layer.id} · ${layer.sound_name || layer.sound_id}`,
      layerId: layer.id, soundId: layer.sound_id, relativePath: layer.path });
  }
  // The endpoint accepts one layer ID. Ambiguous IDs must not select an arbitrary source.
  const counts = new Map<string, number>();
  for (const item of result) counts.set(item.layerId, (counts.get(item.layerId) || 0) + 1);
  return result.filter(item => counts.get(item.layerId) === 1);
}

export function snapSourceFrame(value: number, frames: number): number {
  if (!Number.isFinite(value) || !integer(frames, 1, SOURCE_WAVEFORM.maxFileBytes)) throw new Error('无效样本坐标。');
  return Math.max(0, Math.min(frames, Math.round(value)));
}
/** The CSS enforces zero SVG border/padding, so its DOM rect is the viewBox viewport.
 * preserveAspectRatio=none prevents letterboxing at every responsive width/height. */
export function sourceWaveformFrameAtX(clientX: number, left: number, width: number, frames: number): number {
  if (!Number.isFinite(left) || !Number.isFinite(width) || width <= 0) throw new Error('波形区域尚无有效尺寸。');
  const local = (clientX - left) / width * SOURCE_WAVEFORM.width;
  return snapSourceFrame((local - SOURCE_WAVEFORM.left) / (SOURCE_WAVEFORM.right - SOURCE_WAVEFORM.left) * frames, frames);
}
export const sourceWaveformFrameX = (frame: number, frames: number): number => SOURCE_WAVEFORM.left + snapSourceFrame(frame, frames) / frames * (SOURCE_WAVEFORM.right - SOURCE_WAVEFORM.left);
const seconds = (frame: number, rate: number): string => (frame / rate).toFixed(9).replace(/\.?0+$/, '') || '0';
const amplitudeText = (value: number): string => value >= 10000 ? value.toExponential(5) : String(Number(value.toPrecision(7)));
export function sourceWaveformGeometry(waveform: SourceWaveform): { path: string; amplitude: number; ticks: { frame: number; seconds: string; x: number }[] } {
  let amplitude = 1;
  for (const peak of waveform.peaks) amplitude = Math.max(amplitude, Math.abs(peak.min), Math.abs(peak.max));
  const middle = (SOURCE_WAVEFORM.top + SOURCE_WAVEFORM.bottom) / 2;
  const half = (SOURCE_WAVEFORM.bottom - SOURCE_WAVEFORM.top) / 2;
  const y = (value: number): string => (middle - value / amplitude * half).toFixed(3);
  const path = waveform.peaks.map((peak, index) => {
    const start = sourceWaveformFrameX(index * waveform.bucketFrames, waveform.frames).toFixed(3);
    const end = sourceWaveformFrameX(Math.min(waveform.frames, (index + 1) * waveform.bucketFrames), waveform.frames).toFixed(3);
    return `M ${start} ${y(peak.max)} H ${end} V ${y(peak.min)} H ${start} Z`;
  }).join(' ');
  const frames = [...new Set(Array.from({ length: 5 }, (_, index) => Math.round(waveform.frames * index / 4)))];
  return { path, amplitude, ticks: frames.map(frame => ({ frame, seconds: seconds(frame, waveform.sampleRate), x: sourceWaveformFrameX(frame, waveform.frames) })) };
}

/** Bounded JSON only; never fetch, decode, or play an entire audio file in the browser. */
async function readWaveformJSON(response: Response): Promise<unknown> {
  if (!/^application\/json(?:\s*;|$)/i.test(response.headers.get('content-type') || '')) { await response.body?.cancel().catch(() => {}); throw new Error('源波形服务未返回 JSON。'); }
  const length = response.headers.get('content-length');
  if (length !== null && (!/^\d+$/.test(length) || !integer(Number(length), 0, SOURCE_WAVEFORM.maxResponseBytes))) { await response.body?.cancel().catch(() => {}); throw new Error('源波形响应超过读取上限。'); }
  if (!response.body) throw new Error('源波形服务返回空响应。');
  const reader = response.body.getReader();
  const chunks: Uint8Array[] = []; let size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.byteLength;
      if (size > SOURCE_WAVEFORM.maxResponseBytes) throw new Error('源波形响应超过读取上限。');
      chunks.push(value);
    }
  } catch (error) { await reader.cancel().catch(() => {}); throw error; }
  finally { reader.releaseLock(); }
  const bytes = new Uint8Array(size); let offset = 0;
  for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.byteLength; }
  return JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
}

let sequence = 0;
export function mountSourceWaveform(container: HTMLElement, initial: SourceWaveformModel): SourceWaveformHandle {
  const doc = container.ownerDocument, uid = `source-waveform-${++sequence}`;
  const html = <K extends keyof HTMLElementTagNameMap>(tag: K, className = '', text = ''): HTMLElementTagNameMap[K] => {
    const node = doc.createElement(tag); node.className = className; node.textContent = text; return node;
  };
  const svgNode = <K extends keyof SVGElementTagNameMap>(tag: K): SVGElementTagNameMap[K] => doc.createElementNS('http://www.w3.org/2000/svg', tag);
  const button = (text: string, action: string): HTMLButtonElement => { const node = html('button', 'button', text); node.type = 'button'; node.dataset.waveformAction = action; return node; };
  const label = (text: string, control: HTMLElement): HTMLLabelElement => { const node = html('label', '', text); node.append(control); return node; };
  const root = html('section', 'source-waveform'); root.setAttribute('aria-labelledby', `${uid}-title`);
  const title = html('h3', '', '原始源波形'); title.id = `${uid}-title`;
  const disclaimer = html('p', 'source-waveform-help', '只读查看原始音频源，未应用 gain、Cue 裁切、淡变或场景混音。范围选择仅用于测量，不编辑 Cue，不写入项目或历史，也不播放声音。');
  const toolbar = html('div', 'source-waveform-toolbar');
  const select = html('select'); select.setAttribute('aria-label', '源波形音轨'); select.dataset.waveformControl = 'layer';
  const load = button('显示源波形', 'load'), cancel = button('取消读取', 'cancel'), close = button('关闭波形', 'close');
  toolbar.append(label('选择源音轨', select), load, cancel, close);
  const status = html('p', 'source-waveform-status'); status.setAttribute('role', 'status'); status.setAttribute('aria-live', 'polite'); status.setAttribute('aria-atomic', 'true');
  const content = html('div', 'source-waveform-content'); content.hidden = true;
  const metadata = html('dl', 'source-waveform-metadata');
  const amplitude = html('p', 'source-waveform-amplitude');
  const help = html('p', 'source-waveform-help', '拖动波形选择整样本范围。聚焦波形后，←/→ 将终点移动 1 样本，Shift+←/→ 移动起点；Home/End 到边界，Shift 同样选择起点。Esc 取消当前拖动。也可在下方输入精确样本位置。'); help.id = `${uid}-help`;
  const plot = svgNode('svg'); plot.classList.add('source-waveform-plot'); plot.setAttribute('viewBox', `0 0 ${SOURCE_WAVEFORM.width} ${SOURCE_WAVEFORM.height}`); plot.setAttribute('preserveAspectRatio', 'none');
  plot.setAttribute('role', 'group'); plot.setAttribute('tabindex', '0'); plot.setAttribute('aria-label', '原始源波形，只读范围选择'); plot.setAttribute('aria-describedby', `${uid}-help ${uid}-range`);
  const plotTitle = svgNode('title'), plotDescription = svgNode('desc'), axis = svgNode('g'), peaks = svgNode('path'), highlight = svgNode('rect'), handles = svgNode('path');
  const currentCueMarker = svgNode('path'), proposedCueMarker = svgNode('path'), musicGrid = svgNode('g'); musicGrid.classList.add('source-waveform-music-grid');
  currentCueMarker.classList.add('source-waveform-current-cue'); proposedCueMarker.classList.add('source-waveform-proposed-cue');
  peaks.classList.add('source-waveform-peaks'); highlight.classList.add('source-waveform-highlight'); handles.classList.add('source-waveform-handles');
  for (const node of [axis, peaks, highlight, handles, currentCueMarker, proposedCueMarker, musicGrid]) node.setAttribute('aria-hidden', 'true');
  plot.append(plotTitle, plotDescription, axis, musicGrid, highlight, peaks, handles, currentCueMarker, proposedCueMarker);
  const rangeControls = html('div', 'source-waveform-range-controls');
  const numberInput = (edge: string): HTMLInputElement => { const node = html('input'); node.type = 'number'; node.min = '0'; node.step = '1'; node.required = true; node.dataset.waveformControl = edge; node.setAttribute('aria-describedby', `${uid}-range`); return node; };
  const start = numberInput('start'), end = numberInput('end');
  start.setAttribute('aria-label', '起点样本（包含）'); end.setAttribute('aria-label', '终点样本（不包含）');
  const all = button('选择完整源', 'all'); rangeControls.append(label('起点样本（包含）', start), label('终点样本（不包含）', end), all);
  const range = html('p', 'source-waveform-range'); range.id = `${uid}-range`; range.setAttribute('role', 'status'); range.setAttribute('aria-live', 'polite'); range.setAttribute('aria-atomic', 'true');
  const cuePanel = html('section', 'source-waveform-cue'); cuePanel.setAttribute('aria-labelledby', `${uid}-cue-title`);
  const cueTitle = html('h4', '', '出口 Cue 提案'); cueTitle.id = `${uid}-cue-title`;
  const cueHelp = html('p', 'source-waveform-help', '点击波形选取一个样本，或使用上方终点样本。范围终点用于提案，起点仅用于测量。实线为当前出口，短虚线为候选出口。默认以 25 样本 / tick 吸附到最近 tick，确认后点击“应用出口 Cue”。只修改当前状态的出口 Cue，不裁切原始音频，也不修改入口、淡变或速度。');
  const cueCurrent = html('p', 'source-waveform-cue-current');
  const cueProposal = html('p', 'source-waveform-cue-proposal'); cueProposal.id = `${uid}-cue-proposal`;
  cueProposal.setAttribute('role', 'status'); cueProposal.setAttribute('aria-live', 'polite'); cueProposal.setAttribute('aria-atomic', 'true');
  const cueApply = button('应用出口 Cue', 'apply-exit-cue'); cueApply.setAttribute('aria-describedby', cueProposal.id);
  const musicControls=html('div','source-waveform-music-controls'), musicHint=html('p','source-waveform-help','音乐坐标是当前状态源内的局部位置，不是整首歌曲全局位置。固定 120 BPM · 4/4 · 960 PPQ；小节/拍从 1 开始，拍内 tick 为 0–959。手输坐标精确换算，不吸附。网格仅用于波形样本选点，半格向后取整；越界拒绝，不夹取。');
  const musicBar=numberInput('music-bar'),musicBeat=numberInput('music-beat'),musicTick=numberInput('music-tick');
  musicBar.min=musicBeat.min='1';musicBeat.max='4';musicTick.max='959';
  musicBar.setAttribute('aria-label','局部小节');musicBeat.setAttribute('aria-label','局部拍');musicTick.setAttribute('aria-label','拍内 tick');
  const gridSelect=html('select');gridSelect.dataset.waveformControl='music-grid';gridSelect.setAttribute('aria-label','波形选点网格');
  for(const [value,name] of [['tick','逐 tick（1 tick）'],['quarter','四分音符（960 tick）'],['eighth','八分音符（480 tick）'],['sixteenth','十六分音符（240 tick）']]){const option=html('option','',name);option.value=value;gridSelect.append(option);}gridSelect.value='tick';
  const musicPropose=button('生成精确坐标提案','propose-music-cue'),musicCancel=button('取消 Cue 提案','cancel-music-cue');
  musicControls.append(musicHint,label('局部小节',musicBar),label('局部拍',musicBeat),label('拍内 tick',musicTick),musicPropose,musicCancel,label('波形选点网格',gridSelect));
  cuePanel.append(cueTitle, cueHelp, cueCurrent, musicControls, cueProposal, cueApply); cuePanel.hidden = true;
  const viewport = html('div', 'source-waveform-viewport'); viewport.append(plot);
  content.append(metadata, amplitude, help, viewport, rangeControls, range, cuePanel); root.append(title, disclaimer, toolbar, status, content); container.append(root);

  let model = initial, identity = '', items: SourceWaveformLayer[] = [], selected = '', payload: SourceWaveform | null = null;
  let controller: AbortController | null = null, requestSequence = 0, loading = false, destroyed = false;
  let selection = { start: 0, end: 0 };
  let exactMusicTick:number|null=null,musicDirty=false;
  type GridMode='tick'|'quarter'|'eighth'|'sixteenth';
  let gridMode:GridMode='tick';
  let cuePointSelected = false, cueSubmitted = false, cueApplying = false, rangeInputInvalid = false;
  let drag: { pointerId: number; anchor: number; before: { start: number; end: number }; cuePointBefore: boolean; cueSubmittedBefore: boolean; exactBefore:number|null; musicDirtyBefore:boolean } | null = null;
  const blocked = (): boolean => destroyed || model.disabled || !model.session || model.session.locked || Boolean(model.session.operationId) || !model.token
    || !textId(model.session.id) || !integer(model.session.revision, 0, Number.MAX_SAFE_INTEGER) || !HASH.test(model.session.draft.draft_sha256);
  const currentItem = (): SourceWaveformLayer | undefined => items.find(item => item.key === selected);
  function syncControls(): void {
    const unavailable = blocked(); select.disabled = unavailable || items.length === 0; load.disabled = unavailable || !currentItem() || loading;
    cancel.hidden = !loading; cancel.disabled = !loading || destroyed; close.disabled = destroyed || (!loading && !payload);
    for (const input of [start, end]) input.disabled = unavailable || !payload;
    all.disabled = unavailable || !payload; plot.setAttribute('aria-disabled', String(unavailable || !payload)); root.setAttribute('aria-busy', String(loading));
    drawCueProposal();
  }
  function stopDrag(restore = false): void {
    const active = drag; drag = null;
    if (!active) return;
    if (restore && payload) { selection = active.before; cuePointSelected = active.cuePointBefore; cueSubmitted = active.cueSubmittedBefore; exactMusicTick=active.exactBefore;musicDirty=active.musicDirtyBefore; drawSelection(); }
    try { if (plot.hasPointerCapture(active.pointerId)) plot.releasePointerCapture(active.pointerId); } catch { /* Detached SVG or released pointer. */ }
    drawCueProposal();
  }
  function invalidate(): void {
    ++requestSequence; controller?.abort(); controller = null; loading = false; stopDrag(); payload = null;
    exactMusicTick=null;musicDirty=false;gridMode='tick';gridSelect.value='tick';for(const input of [musicBar,musicBeat,musicTick])input.value='';musicGrid.replaceChildren();
    selection = { start: 0, end: 0 }; content.hidden = true; metadata.replaceChildren(); axis.replaceChildren(); peaks.setAttribute('d', ''); handles.setAttribute('d', '');
    cuePointSelected = false; cueSubmitted = false; cueApplying = false; rangeInputInvalid = false; cuePanel.hidden = true; cueApply.disabled = true; cueCurrent.textContent = ''; cueProposal.textContent = '';
    currentCueMarker.setAttribute('d', ''); proposedCueMarker.setAttribute('d', '');
    highlight.setAttribute('width', '0'); plotTitle.textContent = ''; plotDescription.textContent = ''; amplitude.textContent = ''; range.textContent = ''; start.value = ''; end.value = '';
    for (const input of [start, end]) input.setCustomValidity('');
  }
  function idleStatus(): string {
    if (!model.session) return '打开项目后，可按音轨查看原始源波形。';
    if (blocked()) return '当前会话不可读取源波形；已清除旧数据。';
    if (!items.length) return '当前草稿没有可唯一识别的源音轨。';
    return '选择音轨并点击“显示源波形”。只读取有界峰值摘要，不下载完整音频。';
  }
  function musicAvailable():boolean{return isExitCueMusicProfile(model.session?.draft);}
  function formatMusic(tick:number):string {const p=exitCueTickToMusic(tick);return `${p.bar}:${p.beat}:${p.tickWithinBeat}`;}
  function proposalForSelection():SourceExitCueProposal {
    if(!payload)throw Error('源未加载。');
    if(musicAvailable()&&exactMusicTick!==null){const frame=exactMusicTick*25;if(frame>payload.frames)throw Error('精确 Cue 超出当前源长度；不会夹取到边界。');return {sourceFrame:frame,tick:exactMusicTick,frame,deltaFrames:0};}
    return musicAvailable()&&gridMode!=='tick'?proposeMusicGridExitCue(selection.end,payload.frames,gridMode):proposeSourceExitCue(selection.end,payload.frames);
  }
  function drawMusicGrid():void {
    musicGrid.replaceChildren();if(!payload||!musicAvailable())return;
    for(const mark of exitCueMusicGridLines(payload.frames,gridMode)){
      const x=sourceWaveformFrameX(mark.frame,payload.frames),line=svgNode('line');
      for(const [k,v] of Object.entries({x1:x,x2:x,y1:SOURCE_WAVEFORM.top,y2:SOURCE_WAVEFORM.bottom}))line.setAttribute(k,String(v));
      line.classList.add(mark.isBar?'music-bar-line':'music-beat-line');musicGrid.append(line);
      if(mark.isBar||mark.tickWithinBeat===0){const t=svgNode('text');t.setAttribute('x',String(x));t.setAttribute('y','16');t.setAttribute('text-anchor','middle');t.textContent=`${mark.bar}:${mark.beat}`;musicGrid.append(t);}
    }
  }
  function drawCueProposal(): void {
    const cue = sourceExitCue(model.session, payload);
    const available = model.exitCueEditable === true && typeof model.applyExitCue === 'function' && cue !== null;
    cuePanel.hidden = !available; cueApply.disabled = true;musicControls.hidden=!available||!musicAvailable();
    for(const input of [musicBar,musicBeat,musicTick,gridSelect,musicPropose,musicCancel])input.disabled=blocked()||loading||cueApplying||cueSubmitted||!available;
    drawMusicGrid();
    currentCueMarker.setAttribute('d', ''); proposedCueMarker.setAttribute('d', '');
    disclaimer.textContent = available
      ? '只读查看原始音频源，未应用 gain、Cue 裁切、淡变或场景混音。范围选择仅用于测量，不编辑 Cue，也不播放声音。只有单独点击“应用出口 Cue”才会提交编辑事务。'
      : '只读查看原始音频源，未应用 gain、Cue 裁切、淡变或场景混音。范围选择仅用于测量，不编辑 Cue，不写入项目或历史，也不播放声音。';
    if (!available || !cue || !payload) { cueCurrent.textContent = ''; cueProposal.textContent = ''; return; }
    const marker = (frame: number): string => { const x = sourceWaveformFrameX(frame, payload!.frames); return `M ${x} ${SOURCE_WAVEFORM.top} V ${SOURCE_WAVEFORM.bottom}`; };
    if (cue.frame <= payload.frames) currentCueMarker.setAttribute('d', marker(cue.frame));
    cueCurrent.textContent = `当前状态 ${cue.state} · 段 ${cue.segment} · 出口 ${cue.cue}：${cue.tick} tick / ${cue.frame} 样本。允许 2880–4608 tick（72000–115200 样本），48000 Hz / 120 BPM / 960 PPQ。此编辑用于离线 Build 预览，不支持 Live 试听；入口与淡变不变。`;
    if(musicAvailable())cueCurrent.textContent+=` 当前局部音乐坐标 ${formatMusic(cue.tick)}（小节:拍:拍内tick）。`;
    if(musicDirty){cueProposal.textContent='音乐坐标已修改；请先生成精确坐标提案，旧提案不可应用。';return;}
    if (rangeInputInvalid) { cueProposal.textContent = '不能应用：样本输入无效，请先修正范围；没有提交之前的候选。'; return; }
    if (!cuePointSelected) { cueProposal.textContent = '尚未选择 Cue 候选；请点击波形或修改终点样本。'; return; }
    try {
      const proposal = proposalForSelection();
      proposedCueMarker.setAttribute('d', marker(proposal.frame));
      const delta = `${proposal.deltaFrames >= 0 ? '+' : ''}${proposal.deltaFrames}`;
      cueProposal.textContent = `候选源样本 ${proposal.sourceFrame} → ${proposal.tick} tick / ${proposal.frame} 样本；吸附差 ${delta} 样本（${seconds(proposal.deltaFrames, payload.sampleRate)} 秒）。`
        + (proposal.tick === cue.tick ? ' 与当前 Cue 相同，无需应用。' : cueSubmitted ? ' 已交由编辑事务处理；结果以操作面板和引擎回执为准。' : ' 尚未修改项目，需明确应用。');
      if(musicAvailable())cueProposal.textContent+=` 候选局部音乐坐标 ${formatMusic(proposal.tick)}；${exactMusicTick!==null?'精确输入，不吸附':'波形网格 '+gridMode}。`;
      cueApply.disabled = blocked() || loading || Boolean(drag) || cueApplying || cueSubmitted || proposal.tick === cue.tick;
    } catch (error) { cueProposal.textContent = `不能应用：${error instanceof Error ? error.message : '无效 Cue 提案。'}`; }
  }
  function selectCuePoint(): void { exactMusicTick=null;musicDirty=false;cuePointSelected = true; if (!cueApplying) cueSubmitted = false; }
  function drawSelection(): void {
    if (!payload) return;
    const left = sourceWaveformFrameX(selection.start, payload.frames), right = sourceWaveformFrameX(selection.end, payload.frames);
    highlight.setAttribute('x', String(left)); highlight.setAttribute('y', String(SOURCE_WAVEFORM.top)); highlight.setAttribute('width', String(right - left)); highlight.setAttribute('height', String(SOURCE_WAVEFORM.bottom - SOURCE_WAVEFORM.top));
    handles.setAttribute('d', `M ${left} ${SOURCE_WAVEFORM.top} V ${SOURCE_WAVEFORM.bottom} M ${right} ${SOURCE_WAVEFORM.top} V ${SOURCE_WAVEFORM.bottom}`);
    start.value = String(selection.start); end.value = String(selection.end); start.max = String(selection.end); end.min = String(selection.start); end.max = String(payload.frames);
    for (const input of [start, end]) input.setCustomValidity('');
    rangeInputInvalid = false;
    if (status.textContent?.startsWith('范围未改变')) status.textContent = '只读范围已更新，未修改项目或历史。';
    range.textContent = `只读范围 [${selection.start}, ${selection.end}) 样本 · ${selection.end - selection.start} 样本 · ${seconds(selection.start, payload.sampleRate)}–${seconds(selection.end, payload.sampleRate)} 秒 · 时长 ${seconds(selection.end - selection.start, payload.sampleRate)} 秒。终点不包含在范围内。`;
    drawCueProposal();
  }
  function display(): void {
    if (!payload) return;
    const waveform = payload, geometry = sourceWaveformGeometry(waveform);
    metadata.replaceChildren();
    for (const [name, value] of [
      ['音频源', `${currentItem()?.label || waveform.layerId} · ${waveform.relativePath}`],
      ['原始格式', `${waveform.sampleRate} Hz · ${waveform.channels} 声道 · ${waveform.sampleFormat}`],
      ['源长度', `${waveform.frames} 样本 / 声道 · ${seconds(waveform.frames, waveform.sampleRate)} 秒 · ${waveform.fileBytes} 字节`],
      ['摘要精度', `每桶 ${waveform.bucketFrames} 样本，末桶按实际长度；${waveform.peaks.length} 桶，每桶合并全部声道的真实最小/最大值`],
      ['源文件 SHA-256', waveform.fileSha256], ['草稿绑定', `修订 ${waveform.revision} · ${waveform.draftSha256}`],
    ]) metadata.append(html('dt', '', name), html('dd', '', value));
    amplitude.textContent = geometry.amplitude > 1
      ? `浮点源超出 ±1；纵轴按真实峰值显示为 ±${amplitudeText(geometry.amplitude)}，未削波或伪造峰值。`
      : '纵轴：原始 PCM 归一化幅度 −1 至 +1；未应用增益。';
    amplitude.dataset.overrange = String(geometry.amplitude > 1);
    plotTitle.textContent = `原始源 ${waveform.relativePath}`;
    plotDescription.textContent = `${waveform.frames} 样本，${waveform.sampleRate} Hz，${waveform.channels} 声道；横轴为原始源秒数及整数样本边界，纵轴 ±${amplitudeText(geometry.amplitude)}。每桶跨全部声道的峰值摘要，不是逐样本曲线。`;
    axis.replaceChildren();
    const line = (x1: number, y1: number, x2: number, y2: number): void => { const node = svgNode('line'); for (const [key, value] of Object.entries({ x1, y1, x2, y2 })) node.setAttribute(key, String(value)); axis.append(node); };
    const axisText = (x: number, y: number, value: string, anchor = 'middle'): void => { const node = svgNode('text'); node.setAttribute('x', String(x)); node.setAttribute('y', String(y)); node.setAttribute('text-anchor', anchor); node.textContent = value; axis.append(node); };
    for (const [y, value] of [[SOURCE_WAVEFORM.top, `+${amplitudeText(geometry.amplitude)}`], [(SOURCE_WAVEFORM.top + SOURCE_WAVEFORM.bottom) / 2, '0'], [SOURCE_WAVEFORM.bottom, `−${amplitudeText(geometry.amplitude)}`]] as const) {
      line(SOURCE_WAVEFORM.left, y, SOURCE_WAVEFORM.right, y); axisText(SOURCE_WAVEFORM.left - 8, y + 4, value, 'end');
    }
    for (const tick of geometry.ticks) {
      line(tick.x, SOURCE_WAVEFORM.top, tick.x, SOURCE_WAVEFORM.bottom + 5);
      const anchor = tick.frame === 0 ? 'start' : tick.frame === waveform.frames ? 'end' : 'middle';
      axisText(tick.x, 196, `${tick.seconds} s`, anchor); axisText(tick.x, 218, `${tick.frame} 样本`, anchor);
    }
    peaks.setAttribute('d', geometry.path); selection = { start: 0, end: waveform.frames }; drawSelection(); content.hidden = false;
  }
  async function request(): Promise<void> {
    const item = currentItem(), session = model.session;
    if (blocked() || loading || !item || !session) return;
    invalidate(); loading = true; const sequence = requestSequence; const abort = new AbortController(); controller = abort;
    const binding: SourceWaveformBinding = { sessionId: session.id, revision: session.revision, draftSha256: session.draft.draft_sha256, layerId: item.layerId, soundId: item.soundId, relativePath: item.relativePath };
    status.textContent = '正在读取所选原始源的峰值摘要…'; syncControls();
    try {
      const response = await (model.fetch || fetch)(`/api/sessions/${encodeURIComponent(binding.sessionId)}/waveform`, {
        method: 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', redirect: 'error', signal: abort.signal,
        headers: { 'X-Bugu-Token': model.token, 'Content-Type': 'application/json' },
        body: JSON.stringify({ layerId: binding.layerId, expectedRevision: binding.revision, expectedSourceSha256: binding.draftSha256 }),
      });
      if (destroyed || abort.signal.aborted || sequence !== requestSequence) { await response.body?.cancel().catch(() => {}); return; }
      const value = await readWaveformJSON(response);
      if (destroyed || abort.signal.aborted || sequence !== requestSequence) return;
      if (!response.ok) {
        const diagnostic = record(value) && record(value.error) ? value.error : null;
        const code = diagnostic && typeof diagnostic.code === 'string' ? diagnostic.code.slice(0, 80) : String(response.status);
        const detail = diagnostic && typeof diagnostic.message === 'string' ? diagnostic.message.slice(0, 400) : '请确认当前源和会话仍可读取。';
        throw new Error(/unsupported/i.test(code) ? `此源 WAV 格式暂不支持（${code}）：${detail} 未生成替代波形。` : `无法读取源波形（${code}）：${detail}`);
      }
      payload = validateSourceWaveform(value, binding); display(); status.textContent = '已验证并显示真实原始源峰值；范围选择为只读测量。';
    } catch (error) {
      if (!destroyed && !abort.signal.aborted && sequence === requestSequence) status.textContent = `未显示源波形：${error instanceof Error ? error.message : '读取失败。'}`;
    } finally {
      if (!destroyed && sequence === requestSequence) { loading = false; controller = null; syncControls(); }
    }
  }
  load.addEventListener('click', () => { void request(); });
  cancel.addEventListener('click', () => { if (destroyed || !loading) return; invalidate(); status.textContent = '已取消读取，未保留波形或范围。'; syncControls(); });
  close.addEventListener('click', () => { if (destroyed) return; invalidate(); status.textContent = '已关闭波形，未修改项目或历史。'; syncControls(); });
  select.addEventListener('change', () => {
    if (blocked()) return;
    invalidate(); selected = items.some(item => item.key === select.value) ? select.value : ''; status.textContent = idleStatus(); syncControls();
  });
  all.addEventListener('click', () => { if (blocked() || !payload) return; stopDrag(); selection = { start: 0, end: payload.frames }; selectCuePoint(); drawSelection(); });
  cueApply.addEventListener('click', () => {
    if (blocked() || loading || drag || cueApplying || cueSubmitted || rangeInputInvalid || musicDirty || !cuePointSelected || !payload || model.exitCueEditable !== true || !model.applyExitCue) return;
    const cue = sourceExitCue(model.session, payload), session = model.session;
    if (!cue || !session || session.draft.schema !== 'bugu.sme.web-draft/v3') return;
    let proposal: SourceExitCueProposal;
    try { proposal = proposalForSelection(); } catch { drawCueProposal(); return; }
    if (proposal.tick === cue.tick) return;
    const sequence = requestSequence, apply = model.applyExitCue;
    const command: SetExitCueCommand = { type: 'set-exit-cue', stateId: cue.state, segmentId: cue.segment, cueId: cue.cue,
      expectedTick: cue.tick, tick: proposal.tick, expectedSourceSha256: session.draft.draft_sha256, expectedPolicySha256: session.draft.policy_sha256 };
    cueApplying = true; cueSubmitted = true; drawCueProposal();
    void (async () => {
      try { await apply(command, { sessionId: session.id, revision: session.revision }); }
      catch { if (!destroyed && sequence === requestSequence) status.textContent = '出口 Cue 请求未确认，请查看操作面板；不会自动重试或修改显示中的 Cue。'; }
      finally { if (!destroyed && sequence === requestSequence) { cueApplying = false; drawCueProposal(); } }
    })();
  });
  for(const input of [musicBar,musicBeat,musicTick])input.addEventListener('input',()=>{if(blocked()||!payload||cueApplying||cueSubmitted)return;musicDirty=true;exactMusicTick=null;drawCueProposal();});
  musicPropose.addEventListener('click',()=>{
    if(blocked()||!payload||loading||cueApplying||cueSubmitted||!musicAvailable()||!sourceExitCue(model.session,payload))return;
    stopDrag();exactMusicTick=null;musicDirty=true;
    try{
      const values=[musicBar,musicBeat,musicTick].map(n=>/^\d+$/.test(n.value)?Number(n.value):NaN);
      const tick=musicToExitCueTick({bar:values[0],beat:values[1],tickWithinBeat:values[2]});
      if(tick*25>payload.frames)throw Error('精确 Cue 超出当前源长度；不会夹取到边界。');
      exactMusicTick=tick;musicDirty=false;rangeInputInvalid=false;cuePointSelected=true;cueSubmitted=false;drawCueProposal();
    }catch(error){drawCueProposal();cueProposal.textContent=`不能应用：${error instanceof Error?error.message:'音乐坐标无效'}`;}
  });
  musicCancel.addEventListener('click',()=>{if(blocked()||cueApplying||cueSubmitted)return;stopDrag();exactMusicTick=null;musicDirty=false;cuePointSelected=false;for(const input of [musicBar,musicBeat,musicTick])input.value='';drawCueProposal();});
  gridSelect.addEventListener('change',()=>{
    if(blocked()||!payload||cueApplying||cueSubmitted||!musicAvailable())return;
    if(!['tick','quarter','eighth','sixteenth'].includes(gridSelect.value)){musicDirty=true;drawCueProposal();return;}
    gridMode=gridSelect.value as GridMode;drawCueProposal();
  });
  for (const [edge, control] of [['start', start], ['end', end]] as const) {
    control.addEventListener('change', () => {
      if (blocked() || !payload) return;
      const value = /^\d+$/.test(control.value) ? Number(control.value) : NaN;
      const valid = integer(value, edge === 'end' ? selection.start : 0, edge === 'start' ? selection.end : payload.frames);
      if (!valid) { control.setCustomValidity('请输入范围内的整数样本；起点不能超过终点。'); control.reportValidity(); status.textContent = '范围未改变：请输入有效的整数样本，且起点不超过终点。'; rangeInputInvalid = true; drawCueProposal(); return; }
      stopDrag(); selection = { ...selection, [edge]: value }; if (edge === 'end') selectCuePoint(); drawSelection();
    });
    control.addEventListener('keydown', event => {
      if (blocked() || !payload) return;
      if (event.key === 'Escape') { drawSelection(); return; }
      if (!['ArrowLeft', 'ArrowRight', 'ArrowUp', 'ArrowDown', 'Home', 'End'].includes(event.key)) return;
      event.preventDefault(); moveBoundary(edge, event.key);
    });
  }
  function moveBoundary(edge: 'start' | 'end', key: string): void {
    if (blocked() || !payload) return;
    stopDrag(); const minimum = edge === 'end' ? selection.start : 0, maximum = edge === 'start' ? selection.end : payload.frames;
    const next = key === 'Home' ? minimum : key === 'End' ? maximum : selection[edge] + (['ArrowLeft', 'ArrowDown'].includes(key) ? -1 : 1);
    selection = { ...selection, [edge]: Math.max(minimum, Math.min(maximum, next)) }; if (edge === 'end') selectCuePoint(); drawSelection();
  }
  plot.addEventListener('keydown', event => {
    if (event.key === 'Escape' && drag) { event.preventDefault(); stopDrag(true); return; }
    if (blocked() || !payload || !['ArrowLeft', 'ArrowRight', 'Home', 'End'].includes(event.key)) return;
    event.preventDefault(); moveBoundary(event.shiftKey ? 'start' : 'end', event.key);
  });
  const pointerFrame = (event: PointerEvent): number | null => {
    if (!payload) return null;
    // Decorations belong to the outer viewport. This borderless/padding-free SVG
    // rect already includes horizontal scrolling and uses the same x scale as viewBox.
    const rect = plot.getBoundingClientRect();
    try { return sourceWaveformFrameAtX(event.clientX, rect.left, rect.width, payload.frames); } catch { return null; }
  };
  plot.addEventListener('pointerdown', event => {
    if (blocked() || !payload || event.button !== 0 || drag) return;
    const frame = pointerFrame(event); if (frame === null) return;
    event.preventDefault(); plot.focus(); drag = { pointerId: event.pointerId, anchor: frame, before: { ...selection }, cuePointBefore: cuePointSelected, cueSubmittedBefore: cueSubmitted,exactBefore:exactMusicTick,musicDirtyBefore:musicDirty };
    try { plot.setPointerCapture(event.pointerId); } catch { drag = null; return; }
    selection = { start: frame, end: frame }; selectCuePoint(); drawSelection();
  });
  const extendDrag = (event: PointerEvent): void => {
    if (blocked() || !payload || !drag || drag.pointerId !== event.pointerId) return;
    const frame = pointerFrame(event); if (frame === null) return;
    selection = { start: Math.min(drag.anchor, frame), end: Math.max(drag.anchor, frame) }; drawSelection();
  };
  plot.addEventListener('pointermove', extendDrag);
  plot.addEventListener('pointerup', event => { if (drag?.pointerId !== event.pointerId) return; extendDrag(event); stopDrag(); });
  for (const name of ['pointercancel', 'lostpointercapture'] as const) plot.addEventListener(name, event => { if (drag?.pointerId === event.pointerId) stopDrag(true); });

  function update(next: SourceWaveformModel): void {
    if (destroyed) return;
    const nextItems = sourceWaveformLayers(next.session);
    const nextIdentity = JSON.stringify([next.session?.id, next.session?.projectId, next.session?.revision, next.session?.draft.schema, next.session?.draft.document_revision,
      next.session?.draft.draft_sha256, next.session?.draft.schema === 'bugu.sme.web-draft/v3' ? [next.session.draft.policy_sha256, next.session.draft.base_project_sha256, next.session.draft.plan_sha256, next.session.draft.authority_sha256, next.session.draft.cue_timing, isExitCueMusicProfile(next.session.draft)] : null,
      next.session?.locked, next.session?.operationId, next.disabled, next.token, next.exitCueEditable, nextItems]);
    const changed = nextIdentity !== identity || next.fetch !== model.fetch || next.applyExitCue !== model.applyExitCue;
    model = next; items = nextItems;
    if (changed) {
      invalidate(); identity = nextIdentity; selected = items.some(item => item.key === selected) ? selected : items[0]?.key || '';
      select.replaceChildren(...items.map(item => { const option = html('option', '', item.label); option.value = item.key; return option; }));
      select.value = selected; status.textContent = idleStatus();
    }
    syncControls();
  }
  update(initial);
  return { update, destroy(): void { if (destroyed) return; invalidate(); destroyed = true; syncControls(); root.remove(); } };
}
