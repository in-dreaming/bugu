// A separate preparation workbench: this module never edits a project, session,
// source tray or creation form itself, and never decodes audio in the browser.
export const WAV_PREPARATION_STORAGE = 'bugu.editor.wav-preparation';
const MAX_ORIGINAL = 16 * 1024 * 1024;
const MAX_PACKAGE = 18 * 1024 * 1024;
const REQUEST_SCHEMA = 'bugu.sme.wav-preparation-request/v1';
const TEMPO_SCHEMA = 'bugu.sme.wav-preparation-request/constant-tempo-v1';
const TEMPO_FRAMES: Readonly<Record<string, number>> = Object.freeze({120:384000,125:368640,128:360000,144:320000,150:307200});
export type PreparationTarget = Readonly<{ profile: 'mono48k-eight-second/v1' | 'mono48k-four-bar-constant-tempo/v1'; bpm?: number; frames: number }>;
export function preparationTarget(choice: string): PreparationTarget {
  if (choice === 'legacy') return Object.freeze({ profile: 'mono48k-eight-second/v1', frames: 384000 });
  if (!Object.hasOwn(TEMPO_FRAMES, choice)) throw new Error('请选择八秒或受支持 BPM 的四小节预处理目标。');
  return Object.freeze({ profile: 'mono48k-four-bar-constant-tempo/v1', bpm: Number(choice), frames: TEMPO_FRAMES[choice] });
}
function requestTarget(request: Request): PreparationTarget { return preparationTarget(request.profile === 'mono48k-eight-second/v1' ? 'legacy' : String(request.bpm)); }

const encoder = new TextEncoder();
type Request = Readonly<{
  schema: typeof REQUEST_SCHEMA | typeof TEMPO_SCHEMA; profile: PreparationTarget['profile']; bpm?: number; filename: string; license: string;
  original_bytes: number; original_sha256: string; start_frame_48k: number;
  channel_policy: 'mono_or_stereo_mean/v1'; quantization: 'pcm16_symmetric32767_rne/v1'; acknowledged: true;
}>;
type Range = { start_frame: number; end_frame: number; frames: number };
type Manifest = {
  schema: string; request: Request; request_sha256: string; request_bytes: number;
  original: { filename: string; license: string; rights_verified: false; bytes: number; sha256: string; container: string;
    encoding: string; bits_per_sample: number; valid_bits_per_sample: number; sample_rate_hz: number; channels: number; channel_mask: number; frames: number; fact_present: boolean; metadata_policy: string };
  normalized: { sample_rate_hz: number; channels: number; channel_mask: number; frames: number; samples: number; interleaved_f32le_sha256: string; src_algorithm: string; src_version: number; src_kernel_sha256: string; src_bypass: boolean };
  selection: Range & { excluded_prefix: Range; excluded_suffix: Range; channel_operation: string; mono_f32le_sha256: string };
  prepared: { filename: string; bytes: number; sha256: string; sample_rate_hz: number; channels: number; channel_mask: number; frames: number; bits_per_sample: number; quantization: string };
  scope: { lossless: false; original_retained_separately: true; preparation_provenance: string; musical_quality_gates_passed: false };
};
type Download = { url: string; sha256: string; bytes: number; mediaType: string; filename: string };
type Result = { recoveryScope: 'original-owner-only'; restoreHandles: 'current-server-only'; schema: string; id: string; request: Request; nativeManifest: Manifest; downloads: Record<'original' | 'derived' | 'manifest' | 'package', Download>; restored: boolean };
type Pending = Readonly<{
  schema: 'bugu.sme.browser-wav-preparation/v1'; kind: 'prepare-wav' | 'restore-preparation'; instanceId: string;
  requestId: string; requestJson: string | null; envelopeSha256: string | null; envelopeBytes: number | null;
  candidateId: string | null; catalogFingerprint: string | null; originalSha256: string | null; preparedSha256: string | null;
  operationId: string | null; status: 'unknown' | 'running' | 'succeeded' | 'failed';
}>;
type Catalog = { status: string; fingerprint?: string; preparations?: { id: string; filename: string; blocked: boolean; originalSha256: string; preparedSha256: string }[] };
export type WavPreparationContext = {
  token: string; capable: boolean; connected: boolean; instanceId: string | null; sessionEpoch: number;
  busy: boolean; active: { id: string; kind: string } | null; catalog?: Catalog;
};
export type PreparedDestination = 'stems' | 'media';
type Options = {
  // Capture destination identity before fetching. The receiver must recheck it
  // and current() after any await; files exist only in page memory.
  captureHandoff?: (destination: PreparedDestination, target: PreparationTarget) => (file: File, current: () => boolean) => Promise<void | (() => void)>;
  context: () => WavPreparationContext; changed: () => void; refresh: () => Promise<void> };
const digest = async (bytes: Uint8Array<ArrayBuffer>): Promise<string> => Array.from(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes)), value => value.toString(16).padStart(2, '0')).join('');
const hash = (value: unknown): value is string => typeof value === 'string' && /^[a-f0-9]{64}$/.test(value);
const identifier = (value: unknown): value is string => typeof value === 'string' && /^[a-zA-Z0-9_-]{1,128}$/.test(value);
const controls = /[\x00-\x1f\x7f-\x9f]/u;

/** No floating point multiplication of a decimal input: milliseconds × 48. */
export function parsePreparationStart(value: string): number {
  if (!/^(?:0|[1-9][0-9]*)(?:\.[0-9]{1,3})?$/.test(value)) throw new Error('起点请输入 0–8 秒的十进制数，最多三位小数，例如 0.125。');
  const [whole, fraction = ''] = value.split('.');
  if (whole.length > 1) throw new Error('起点须在 0–8 秒内。');
  const milliseconds = Number(whole) * 1000 + Number(fraction.padEnd(3, '0'));
  if (milliseconds > 8000) throw new Error('起点须在 0–8 秒内。');
  return milliseconds * 48;
}
function exactSeconds(frame: number): string { return (frame / 48000).toFixed(3); }
function interval(range: Range): string {
  const seconds = (frame: number): string => frame % 48 === 0 ? exactSeconds(frame) : `${frame}/48000（约 ${(frame / 48000).toFixed(6)}）`;
  return `[${range.start_frame}, ${range.end_frame}) 帧（${seconds(range.start_frame)}–${seconds(range.end_frame)} 秒，${range.frames} 帧）`;
}
function validRequest(value: unknown): value is Request {
  if (!value || typeof value !== 'object') return false;
  const r = value as Request;
  return Object.keys(r).sort().join(',') === (r.profile === 'mono48k-eight-second/v1' ? 'acknowledged,channel_policy,filename,license,original_bytes,original_sha256,profile,quantization,schema,start_frame_48k' : 'acknowledged,bpm,channel_policy,filename,license,original_bytes,original_sha256,profile,quantization,schema,start_frame_48k') &&
    ((r.schema === REQUEST_SCHEMA && r.profile === 'mono48k-eight-second/v1' && r.bpm === undefined) || (r.schema === TEMPO_SCHEMA && r.profile === 'mono48k-four-bar-constant-tempo/v1' && typeof r.bpm === 'number' && Number.isInteger(r.bpm) && Object.hasOwn(TEMPO_FRAMES, String(r.bpm)))) && r.channel_policy === 'mono_or_stereo_mean/v1' &&
    r.quantization === 'pcm16_symmetric32767_rne/v1' && r.acknowledged === true && typeof r.filename === 'string' &&
    r.filename.length > 0 && /\.wav$/i.test(r.filename) && !/[\\/]/.test(r.filename) && !controls.test(r.filename) && !/[\ud800-\udfff]/u.test(r.filename) && encoder.encode(r.filename).length <= 255 &&
    typeof r.license === 'string' && !!r.license && r.license === r.license.trim() && !controls.test(r.license) && !/[\ud800-\udfff]/u.test(r.license) && encoder.encode(r.license).length <= 1024 &&
    Number.isSafeInteger(r.original_bytes) && r.original_bytes >= 12 && r.original_bytes <= MAX_ORIGINAL && hash(r.original_sha256) &&
    Number.isSafeInteger(r.start_frame_48k) && r.start_frame_48k >= 0 && r.start_frame_48k <= 384000;
}
function sameRequest(a: unknown, b: unknown): boolean {
  return validRequest(a) && validRequest(b) && (Object.keys(a) as (keyof Request)[]).every(key => a[key] === b[key]);
}
export function preparationEnvelope(requestJson: string, original: Uint8Array<ArrayBuffer>): Uint8Array<ArrayBuffer> {
  const request = encoder.encode(requestJson);
  if (request.length > 16384 || original.length > MAX_ORIGINAL) throw new Error('预处理请求超过大小限制。');
  const bytes = new Uint8Array(12 + request.length + original.length);
  bytes.set(encoder.encode('BUGUWAV1')); new DataView(bytes.buffer).setUint32(8, request.length, true);
  bytes.set(request, 12); bytes.set(original, 12 + request.length); return bytes;
}
function readPending(): { pending: Pending | null; invalid: boolean } {
  try {
    const saved = sessionStorage.getItem(WAV_PREPARATION_STORAGE);
    if (!saved) return { pending: null, invalid: false };
    if (saved.length > 24000) throw new Error('oversize');
    const p = JSON.parse(saved) as Pending;
    if (!p || p.schema !== 'bugu.sme.browser-wav-preparation/v1' || !identifier(p.instanceId) || !identifier(p.requestId) ||
      (p.operationId !== null && !identifier(p.operationId)) || !['unknown', 'running', 'succeeded', 'failed'].includes(p.status)) throw new Error('identity');
    if (p.kind === 'prepare-wav') {
      if (typeof p.requestJson !== 'string' || !validRequest(JSON.parse(p.requestJson)) || (JSON.parse(p.requestJson) as Request).start_frame_48k % 48 !== 0 || !hash(p.envelopeSha256) ||
        p.envelopeBytes !== 12 + encoder.encode(p.requestJson).length + (JSON.parse(p.requestJson) as Request).original_bytes) throw new Error('request');
    } else if (p.kind !== 'restore-preparation' || !identifier(p.candidateId) || !hash(p.catalogFingerprint) || !hash(p.originalSha256) || !hash(p.preparedSha256)) throw new Error('restore');
    // Explicit projection: browser recovery never retains audio or unknown fields.
    return { pending: Object.freeze({ schema: p.schema, kind: p.kind, instanceId: p.instanceId, requestId: p.requestId,
      requestJson: p.requestJson, envelopeSha256: p.envelopeSha256, envelopeBytes: p.envelopeBytes,
      candidateId: p.candidateId, catalogFingerprint: p.catalogFingerprint, originalSha256: p.originalSha256,
      preparedSha256: p.preparedSha256, operationId: p.operationId, status: p.status }), invalid: false };
  } catch { return { pending: null, invalid: true }; }
}
class PreparationError extends Error {
  readonly status: number; readonly code: string;
  constructor(message: string, status = 0, code = '') { super(message); this.status = status; this.code = code; }
}
async function responseJson(response: Response): Promise<unknown> {
  let value: unknown;
  try { value = await response.json(); } catch { throw new PreparationError('服务响应无法确认；保留原请求标识，请查询或明确重试。'); }
  if (!response.ok) {
    const error = (value as { error?: { message?: string; code?: string } })?.error;
    throw new PreparationError(error?.message || '本地服务拒绝请求。', response.status, error?.code || '');
  }
  return value;
}

export function mountWavPreparation(options: Options): { update(): void; busy(): boolean; isOpen(): boolean } {
  const get = <T extends HTMLElement>(name: string): T => {
    const result = document.getElementById(name); if (!result) throw new Error(`缺少界面元素：${name}`); return result as T;
  };
  const dialog = get<HTMLDialogElement>('wav-preparation-dialog'), form = get<HTMLFormElement>('wav-preparation-form');
  const entry = get<HTMLButtonElement>('open-wav-preparation'), close = get<HTMLButtonElement>('close-wav-preparation');
  const file = get<HTMLInputElement>('wav-preparation-file'), license = get<HTMLInputElement>('wav-preparation-license');
  const target = get<HTMLSelectElement>('wav-preparation-target');
  const start = get<HTMLInputElement>('wav-preparation-start'), ack = get<HTMLInputElement>('wav-preparation-ack');
  const submit = get<HTMLButtonElement>('submit-wav-preparation'), check = get<HTMLButtonElement>('check-wav-preparation');
  const retryRestore = get<HTMLButtonElement>('retry-wav-preparation-restore');
  const message = get('wav-preparation-message'), windowText = get('wav-preparation-window');
  const resultPanel = get('wav-preparation-result'), recoveryPanel = get('wav-preparation-recovery');
  const loaded = readPending(); let pending = loaded.pending;
  let generation = 0, sessionEpoch = options.context().sessionEpoch, working = false, result: Result | null = null;
  let downloadController: AbortController | null = null;
  let transferring = false, handoffCloses = 0;
  const objectUrls = new Set<string>();
  let text = loaded.invalid ? '本页预处理记录无法读取。已保留记录，请先核对原服务回执，不要重复提交。' : '';
  const unfinished = (): boolean => !!pending && !['succeeded', 'failed'].includes(pending.status);
  const sameInstance = (): boolean => !!pending && pending.instanceId === options.context().instanceId;
  const allowed = (): boolean => {
    const c = options.context();
    return c.capable && c.connected && !!c.instanceId && !c.busy && !downloadController && (!c.active || c.active.id === pending?.operationId || (unfinished() && sameInstance()));
  };
  const owned = (owner: number): boolean => dialog.open && owner === generation && sessionEpoch === options.context().sessionEpoch;
  const setPending = (next: Pending): void => {
    const newIdentity = !pending || pending.requestId !== next.requestId || pending.instanceId !== next.instanceId;
    try {
      // Explicit stopped-owner recovery retains stale unresolved metadata.
      if (pending && unfinished() && newIdentity) {
        sessionStorage.setItem(`${WAV_PREPARATION_STORAGE}.retained.${pending.instanceId}.${pending.requestId}`, JSON.stringify(pending));
      }
      sessionStorage.setItem(WAV_PREPARATION_STORAGE, JSON.stringify(next));
    } catch {
      if (newIdentity) throw new Error('浏览器无法保留固定请求记录，未提交新请求。请允许当前标签页存储后再试。');
      // The previously persisted unknown request is still safe to explicitly
      // retry with identical bytes after refresh; keep the new ID in memory.
    }
    pending = Object.freeze(next);
  };
  const samePending = (p: Pending): boolean => pending?.requestId === p.requestId && pending.instanceId === p.instanceId;
  const node = <K extends keyof HTMLElementTagNameMap>(tag: K, content = ''): HTMLElementTagNameMap[K] => { const n = document.createElement(tag); n.textContent = content; return n; };
  const releaseDownloads = (): void => { downloadController?.abort(); downloadController = null; for (const url of objectUrls) URL.revokeObjectURL(url); objectUrls.clear(); };
  const invalidate = (): void => { generation++; ack.checked = false; result = null; resultPanel.replaceChildren(); resultPanel.hidden = true; releaseDownloads(); };
  function restoreFields(restored?: Request): void {
    if (!restored && !pending?.requestJson) return;
    const r = restored || JSON.parse(pending!.requestJson!) as Request; license.value = r.license; start.value = exactSeconds(r.start_frame_48k); target.value = r.profile === 'mono48k-eight-second/v1' ? 'legacy' : String(r.bpm);
  }
  function signal(): void { update(); options.changed(); }
  function update(): void {
    const c = options.context();
    if (sessionEpoch !== c.sessionEpoch) { sessionEpoch = c.sessionEpoch; invalidate(); text = '工作副本已变化，旧结果不覆盖当前界面；可明确查询原操作。'; }
    entry.disabled = !c.capable || !c.connected;
    entry.title = c.capable ? '独立准备单个原始 WAV，不改变项目。' : '本机未启用独立 WAV 预处理能力。';
    const locked = unfinished();
    target.disabled = locked || working; license.disabled = locked || working; start.disabled = locked || working;
    file.disabled = working || (locked && pending?.kind === 'restore-preparation');
    ack.disabled = working;
    submit.disabled = loaded.invalid || working || !!result || !allowed() || !ack.checked || (locked && (!sameInstance() || pending?.kind !== 'prepare-wav' || !!pending.operationId));
    submit.textContent = locked ? '以原标识明确重试（须选择同一文件）' : '准备这个 WAV';
    check.hidden = !pending?.operationId;
    check.disabled = working || !sameInstance() || !c.connected || !c.capable;
    check.textContent = '查询原操作结果（恢复原参数）';
    try {
      const frame = parsePreparationStart(start.value), selected = preparationTarget(target.value);
      windowText.textContent = `请求${selected.bpm === undefined ? '八秒' : `${selected.bpm} BPM 四小节`}（${selected.frames} 帧）半开区间 [${exactSeconds(frame)}, ${exactSeconds(frame + selected.frames)}) 秒，即 48 kHz 帧 [${frame}, ${frame + selected.frames})。完整源范围由原生工具核验；绝不自动移动窗口。`;
    } catch (error) { windowText.textContent = (error as Error).message; }
    message.textContent = loaded.invalid ? '本页预处理记录无法读取。已保留记录，请先核对原服务回执，不要重复提交。' : pending && !sameInstance() ? '原请求属于不同或尚未确认的服务实例，禁止重发或查询旧句柄。请核对旧目录与下方明确的预处理恢复候选。' : text || (locked ? pending?.operationId ? '已登记原操作。关闭不是取消；可查询结果。' : '上次响应未确认；不会自动重发。刷新后须重新选择同名、同字节的原始 WAV，核对声明与区间并重新勾选，保留原请求标识。' : '尚未提交。文件或参数变化会清除确认与旧结果。');
    retryRestore.hidden = pending?.kind !== 'restore-preparation' || !!pending.operationId || !unfinished();
    retryRestore.disabled = working || !sameInstance() || !allowed();
    renderRecovery();
  }
  function renderRecovery(): void {
    recoveryPanel.replaceChildren();
    const c = options.context(), catalog = c.catalog;
    recoveryPanel.append(node('h3', '旧服务的已完成 WAV 预处理'));
    recoveryPanel.append(node('p', '与工作副本恢复分开。明确恢复只重新核验原始文件、转换证据与当前可信工具，再生成本服务下载句柄；不重新转换，不创建或切换项目。'));
    recoveryPanel.append(node('p', '请保留首次完成预处理的原服务工作目录。恢复后的下载句柄仅当前服务有效；下次仍须从首次完成目录恢复，不能从仅做过恢复的目录继续转移。'));
    if (!catalog?.preparations?.length) { recoveryPanel.append(node('p', '没有可用的已完成预处理候选。未完成操作不作为可恢复结果。')); return; }
    for (const candidate of catalog.preparations) {
      const button = node('button', `恢复预处理：${candidate.filename}`); button.type = 'button'; button.className = 'button';
      button.disabled = working || (unfinished() && sameInstance()) || !allowed() || candidate.blocked || catalog.status === 'blocked' || !hash(catalog.fingerprint);
      const frozenCandidate = Object.freeze({ ...candidate }), fingerprint = catalog.fingerprint || '';
      button.addEventListener('click', () => { void restore(frozenCandidate, fingerprint); }); recoveryPanel.append(button);
    }
  }
  async function restore(candidate: NonNullable<Catalog['preparations']>[number], fingerprint: string): Promise<void> {
    const c = options.context();
    const current = c.catalog?.preparations?.find(value => value.id === candidate.id);
    if (!dialog.open || working || (unfinished() && sameInstance()) || !allowed() || !current || current.blocked || current.filename !== candidate.filename || current.originalSha256 !== candidate.originalSha256 || current.preparedSha256 !== candidate.preparedSha256 || c.catalog?.status === 'blocked' || c.catalog?.fingerprint !== fingerprint || !hash(fingerprint)) return;
    invalidate(); const owner = generation;
    try { setPending({ schema: 'bugu.sme.browser-wav-preparation/v1', kind: 'restore-preparation', instanceId: c.instanceId!,
      requestId: crypto.randomUUID(), requestJson: null, envelopeSha256: null, envelopeBytes: null, candidateId: candidate.id,
      catalogFingerprint: fingerprint, originalSha256: candidate.originalSha256, preparedSha256: candidate.preparedSha256, operationId: null, status: 'unknown' });
    await send(pending!, owner);
    } catch (error) { if (owned(owner)) { text = (error as Error).message; signal(); } }
  }
  async function prepare(): Promise<void> {
    if (!dialog.open || working || result || loaded.invalid || !allowed() || !ack.checked) return;
    const retry = unfinished() ? pending : null;
    if (retry && (!sameInstance() || retry.kind !== 'prepare-wav' || retry.operationId)) return;
    const chosen = file.files?.[0], declaration = license.value.trim(), inputStart = start.value, inputTarget = target.value;
    const owner = generation, c = options.context();
    working = true; text = '读取并核对原始字节，尚未提交原生转换。'; signal();
    try {
      if (!chosen || file.files?.length !== 1 || chosen.size < 12 || chosen.size > MAX_ORIGINAL) throw new Error('请选择一个 12 字节至 16 MiB 的原始 WAV。');
      const frame = parsePreparationStart(inputStart), selected = preparationTarget(inputTarget);
      const base = { schema: selected.bpm === undefined ? REQUEST_SCHEMA : TEMPO_SCHEMA, profile: selected.profile, ...(selected.bpm === undefined ? {} : { bpm: selected.bpm }), filename: chosen.name, license: declaration,
        original_bytes: chosen.size, original_sha256: '0'.repeat(64), start_frame_48k: frame,
        channel_policy: 'mono_or_stereo_mean/v1', quantization: 'pcm16_symmetric32767_rne/v1', acknowledged: true } as Request;
      if (!validRequest(base)) throw new Error('文件名或权利声明无效。文件名须为无路径的 .wav 名称（≤255 UTF-8 字节），声明非空、无控制字符（≤1024 UTF-8 字节）。');
      const bytes = new Uint8Array(await chosen.arrayBuffer());
      if (!owned(owner) || file.files?.[0] !== chosen || license.value.trim() !== declaration || start.value !== inputStart || target.value !== inputTarget || !ack.checked) return;
      if (bytes.length !== chosen.size) throw new Error('读取字节数与所选文件不一致。');
      const originalSha256 = await digest(bytes);
      if (!owned(owner) || !allowed() || target.value !== inputTarget || file.files?.[0] !== chosen || license.value.trim() !== declaration || start.value !== inputStart || !ack.checked) return;
      const request = Object.freeze({ ...base, original_sha256: originalSha256 });
      const requestJson = retry?.requestJson || JSON.stringify(request);
      if (retry && !sameRequest(JSON.parse(requestJson), request)) throw new Error('重新选择的文件、声明或区间与原请求不符；不得用旧标识转换其他内容。');
      const body = preparationEnvelope(requestJson, bytes), envelopeSha256 = await digest(body);
      if (!owned(owner) || !allowed() || !ack.checked || target.value !== inputTarget || file.files?.[0] !== chosen || license.value.trim() !== declaration || start.value !== inputStart) return;
      if (retry && (retry.envelopeSha256 !== envelopeSha256 || retry.envelopeBytes !== body.length)) throw new Error('上传字节与原请求不符，未重发。');
      if (!retry) setPending({ schema: 'bugu.sme.browser-wav-preparation/v1', kind: 'prepare-wav', instanceId: c.instanceId!,
        requestId: crypto.randomUUID(), requestJson, envelopeSha256, envelopeBytes: body.length, candidateId: null,
        catalogFingerprint: null, originalSha256: request.original_sha256, preparedSha256: null, operationId: null, status: 'unknown' });
      // Only frozen metadata is persisted before POST. Audio remains local to this call.
      working = false; await send(pending!, owner, body);
    } catch (error) { if (owned(owner)) text = (error as Error).message; }
    finally { working = false; signal(); }
  }
  async function send(p: Pending, owner: number, body?: Uint8Array<ArrayBuffer>): Promise<void> {
    if (!samePending(p) || !sameInstance() || working) return;
    working = true; if (owned(owner)) text = '已发送固定请求。关闭窗口不会取消原生操作。'; signal();
    try {
      const c = options.context();
      const response = await fetch(p.kind === 'prepare-wav' ? '/api/audio/prepare-wav' : '/api/recovery/preparations/restore', {
        method: 'POST', mode: 'same-origin', credentials: 'same-origin', cache: 'no-store',
        headers: p.kind === 'prepare-wav' ? { 'Content-Type': 'application/octet-stream', 'X-Bugu-Token': c.token,
          'X-Bugu-Request-Id': p.requestId, 'X-Bugu-Instance-Id': p.instanceId,
          'X-Bugu-Archive-Sha256': p.envelopeSha256!, 'X-Bugu-Archive-Bytes': String(p.envelopeBytes) } : { 'Content-Type': 'application/json', 'X-Bugu-Token': c.token },
        body: p.kind === 'prepare-wav' ? body : JSON.stringify({ candidateId: p.candidateId, catalogFingerprint: p.catalogFingerprint, requestId: p.requestId, instanceId: p.instanceId }),
      });
      const accepted = await responseJson(response) as { operationId?: string };
      if (!identifier(accepted?.operationId)) throw new PreparationError('操作响应缺少有效标识；保留原请求，结果仍未知。');
      if (!samePending(p)) return;
      setPending({ ...p, operationId: accepted.operationId, status: 'running' });
      if (!owned(owner) || !sameInstance()) return;
      working = false; await poll(pending!, owner);
    } catch (error) {
      if (!samePending(p)) return;
      const definitive = error instanceof PreparationError && error.status >= 400 && error.status < 500 && error.status !== 409 && !/instance|conflict|request_id/.test(error.code);
      if (definitive) setPending({ ...p, status: 'failed' });
      if (owned(owner)) text = `${(error as Error).message}${definitive ? ' 请求被明确拒绝，未开始新的转换。' : ' 结果未确认，不会自动重发；请保留原请求并核对。'}`;
    } finally { working = false; signal(); }
  }
  async function poll(p: Pending, owner: number): Promise<void> {
    if (!p.operationId || !sameInstance() || working) return;
    working = true; signal();
    try {
      while (owned(owner) && samePending(p) && sameInstance()) {
        const c = options.context();
        const operation = await responseJson(await fetch(`/api/operations/${encodeURIComponent(p.operationId)}`, {
          mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: { 'X-Bugu-Token': c.token },
        })) as { id: string; kind: string; status: string; phase: string; receiptStatus: string; wavPreparation?: Result; diagnostics?: { message: string }[] };
        if (!samePending(p)) return;
        if (operation.id !== p.operationId || operation.kind !== p.kind) throw new Error('原操作标识或类型不符，未采用返回结果。');
        if (!owned(owner) || !sameInstance()) return;
        if (operation.status === 'running') { text = `原生预处理进行中（${operation.phase}）。关闭不是取消。`; signal(); await new Promise(resolve => window.setTimeout(resolve, 700)); continue; }
        if (operation.status === 'succeeded') {
          if (operation.receiptStatus !== 'persisted') throw new Error('最终回执尚未确认，不能显示成功下载。');
          const value = operation.wavPreparation;
          if (!value || !await validResult(value, p)) throw new Error('原生结果与固定请求或下载证据不符，未显示成功。');
          if (!owned(owner) || !samePending(p) || !sameInstance()) return;
          setPending({ ...p, status: 'succeeded' }); restoreFields(value.request); result = value; renderResult(value, owner);
          text = '原生转换与回执已核验。请分别保管原始文件和准备包；尚未保存到你的本机，也未加入项目。';
        } else if (operation.status === 'failed' || operation.status === 'cancelled') {
          setPending({ ...p, status: 'failed' }); text = `原操作未完成：${operation.diagnostics?.map(d => d.message).join('；') || operation.status}。诊断证据保留在服务目录。`;
        } else throw new Error('未知操作状态，保留原请求。');
        await options.refresh(); return;
      }
    } catch (error) { if (owned(owner)) text = `暂不能确认原操作：${(error as Error).message}。不会重新提交。`; }
    finally { working = false; signal(); }
  }
  async function validResult(value: Result, p: Pending): Promise<boolean> {
    if (value.recoveryScope !== 'original-owner-only' || value.restoreHandles !== 'current-server-only' || value.schema !== 'bugu.sme.web-wav-preparation/v1' || !identifier(value.id) || value.restored !== (p.kind === 'restore-preparation') || !validRequest(value.request)) return false;
    const m = value.nativeManifest, r = value.request;
    if (!m || m.schema !== (r.bpm === undefined ? 'bugu.sme.wav-preparation-manifest/v1' : 'bugu.sme.wav-preparation-manifest/constant-tempo-v1') || !sameRequest(m.request, r)) return false;
    if (p.requestJson && (!sameRequest(r, JSON.parse(p.requestJson)) || m.request_sha256 !== await digest(encoder.encode(p.requestJson)) || m.request_bytes !== encoder.encode(p.requestJson).length)) return false;
    if (!hash(m.request_sha256) || m.original?.sha256 !== r.original_sha256 || m.original.bytes !== r.original_bytes || m.original.filename !== r.filename || m.original.license !== r.license || m.original.rights_verified !== false) return false;
    if (![44100, 48000, 96000].includes(m.original.sample_rate_hz) || ![1, 2].includes(m.original.channels) || m.original.channel_mask !== (m.original.channels === 1 ? 4 : 3) || !Number.isSafeInteger(m.original.frames) || m.original.frames < m.original.sample_rate_hz * 8 || m.original.frames > m.original.sample_rate_hz * 16) return false;
    if (m.normalized?.sample_rate_hz !== 48000 || m.normalized.channels !== m.original.channels || m.normalized.channel_mask !== m.original.channel_mask || !Number.isSafeInteger(m.normalized.frames) || m.normalized.frames < 384000 || m.normalized.frames > 768000) return false;
    const s = m.selection, frames = requestTarget(r).frames;
    if (!s || s.start_frame !== r.start_frame_48k || s.end_frame !== s.start_frame + frames || s.frames !== frames || s.end_frame > m.normalized.frames || s.excluded_prefix?.start_frame !== 0 || s.excluded_prefix.end_frame !== s.start_frame || s.excluded_prefix.frames !== s.start_frame || s.excluded_suffix?.start_frame !== s.end_frame || s.excluded_suffix.end_frame !== m.normalized.frames || s.excluded_suffix.frames !== m.normalized.frames - s.end_frame || s.channel_operation !== (m.original.channels === 1 ? 'mono_copy_f32/v1' : 'stereo_mean_f64_then_f32/v1')) return false;
    if (m.prepared?.filename !== 'prepared.wav' || m.prepared.bytes !== 44 + 2 * frames || m.prepared.sample_rate_hz !== 48000 || m.prepared.channels !== 1 || m.prepared.frames !== frames || m.prepared.bits_per_sample !== 16 || m.prepared.quantization !== r.quantization || m.scope?.lossless !== false || m.scope.original_retained_separately !== true || m.scope.preparation_provenance !== 'separate_package_not_project_portable_zip' || m.scope.musical_quality_gates_passed !== false) return false;
    if (p.kind === 'restore-preparation' && (p.originalSha256 !== m.original.sha256 || p.preparedSha256 !== m.prepared.sha256)) return false;
    for (const [role, cap] of [['original', MAX_ORIGINAL], ['derived', 768044], ['manifest', 16384], ['package', MAX_PACKAGE]] as const) {
      const d = value.downloads?.[role];
      if (!d || d.url !== `/api/audio/preparations/${encodeURIComponent(value.id)}/${role}` || !hash(d.sha256) || !Number.isSafeInteger(d.bytes) || d.bytes <= 0 || d.bytes > cap || typeof d.mediaType !== 'string' || typeof d.filename !== 'string' || !d.filename || /[\\/]/.test(d.filename) || controls.test(d.filename)) return false;
    }
    return value.downloads.original.sha256 === m.original.sha256 && value.downloads.original.bytes === m.original.bytes && value.downloads.derived.sha256 === m.prepared.sha256 && value.downloads.derived.bytes === m.prepared.bytes;
  }
  function renderResult(value: Result, owner: number): void {
    resultPanel.replaceChildren(); resultPanel.hidden = false;
    const m = value.nativeManifest, facts = node('dl');
    resultPanel.append(node('h3', value.restored ? '已明确恢复的原生预处理结果' : '原生预处理结果'));
    const fact = (label: string, content: string): void => { facts.append(node('dt', label), node('dd', content)); };
    fact('完整原始文件', `${m.original.filename} · ${m.original.bytes} 字节 · ${m.original.sample_rate_hz} Hz · ${m.original.channels === 1 ? '单声道 FC' : '双声道 FL+FR'}（mask ${m.original.channel_mask}）`);
    fact('完整源时长', `${m.original.frames} / ${m.original.sample_rate_hz} 秒 ≈ ${(m.original.frames / m.original.sample_rate_hz).toFixed(6)} 秒（${m.original.frames} 源帧）`);
    fact('原始编码', `${m.original.encoding} · ${m.original.bits_per_sample} 位 / 有效 ${m.original.valid_bits_per_sample} 位 · ${m.original.container} · fact ${m.original.fact_present ? '有' : '无'}`);
    fact('权利声明（未核实）', m.original.license);
    fact('完整 48 kHz 音频', `${m.normalized.frames} 帧 · ${m.normalized.channels} 声道；${m.normalized.src_algorithm} v${m.normalized.src_version}，${m.normalized.src_bypass ? '48 kHz 输入旁路 SRC' : '固定 SRC 重采样'}`);
    fact('实际选取区间', interval(m.selection));
    fact('排除的前段', interval(m.selection.excluded_prefix)); fact('排除的后段', interval(m.selection.excluded_suffix));
    fact('实际声道处理', m.selection.channel_operation === 'mono_copy_f32/v1' ? '单声道 f32 复制' : '双声道 f64 (L+R)/2 后转 f32，可能发生相位抵消');
    fact('准备目标', value.request.bpm === undefined ? '原有八秒 profile' : `恒定 ${value.request.bpm} BPM · 四小节（只裁剪，不检测或拉伸速度）`);
    fact('准备后的 WAV', `prepared.wav · 单声道 FC · 48000 Hz · PCM16 · ${m.prepared.frames} 帧 / ${exactSeconds(m.prepared.frames)} 秒 · ${m.prepared.bytes} 字节`);
    fact('量化规则', `${m.prepared.quantization}：乘 32767、最近偶数舍入；非无损，无补零、限幅、归一化、抖动或窗口调整。`);
    fact('原始 SHA-256', m.original.sha256); fact('准备后 SHA-256', m.prepared.sha256);
    resultPanel.append(facts, node('p', '请保留首次完成预处理的原服务工作目录。恢复后的下载句柄仅当前服务有效；下次恢复仍须选择首次完成目录，不能使用仅做过恢复的目录。'), node('p', '以下是四种不同文件。准备包保留原始素材与转换证据；后续项目只绑定规范 WAV，不携带这条证据链。尚未通过项目音源质量检查。可下载后手动选择，或明确交给下方创作表单；仍须审核声明并提交原生检查。'));
    if (options.captureHandoff) for (const [destination, label] of [['stems', '添加 prepared.wav 到新建暂存区（不分配槽）'], ['media', '将 prepared.wav 交给音源更新表单（不提交）']] as const) {
      if (destination === 'media' && value.request.bpm !== undefined) continue;
      const button = node('button', label); button.type = 'button'; button.className = 'button'; button.id = `use-prepared-${destination}`;
      button.addEventListener('click', () => { void download(value, 'derived', owner, destination); }); resultPanel.append(button);
    }
    for (const [role, label] of [['original', '下载原始 WAV'], ['derived', '下载 prepared.wav（准备后的 WAV）'], ['manifest', '下载原生转换 manifest.json'], ['package', '下载独立准备包（原始文件 + 转换证据）']] as const) {
      const link = node('a', label); link.href = value.downloads[role].url; link.className = 'button'; link.download = value.downloads[role].filename;
      link.addEventListener('click', event => { event.preventDefault(); void download(value, role, owner); }); resultPanel.append(link);
    }
  }
  async function download(value: Result, role: keyof Result['downloads'], owner: number, destination?: PreparedDestination): Promise<void> {
    if (!owned(owner) || result !== value || !sameInstance() || downloadController || transferring) return;
    let receive: ReturnType<NonNullable<Options['captureHandoff']>> | undefined;
    try { if (destination) receive = options.captureHandoff?.(destination, requestTarget(value.request)); }
    catch (error) { text = (error as Error).message; update(); return; }
    const controller = new AbortController(); downloadController = controller; signal();
    try {
      const d = value.downloads[role], response = await fetch(d.url, { mode: 'same-origin', credentials: 'same-origin', cache: 'no-store', headers: { 'X-Bugu-Token': options.context().token }, signal: controller.signal });
      if (!response.ok) throw new Error('服务拒绝下载，文件封印可能无法确认。');
      const declared = response.headers.get('content-length');
      if (declared !== null && Number(declared) !== d.bytes) throw new Error('下载长度不符。');
      if (!response.body) throw new Error('下载缺少数据流。');
      const reader = response.body.getReader(), chunks: Uint8Array<ArrayBuffer>[] = []; let length = 0;
      try { for (;;) { const part = await reader.read(); if (part.done) break; length += part.value.length; if (length > d.bytes) throw new Error('下载超过固定长度。'); chunks.push(new Uint8Array(part.value)); } }
      finally { await reader.cancel(); }
      const bytes = new Uint8Array(length); let offset = 0; for (const chunk of chunks) { bytes.set(chunk, offset); offset += chunk.length; }
      if (length !== d.bytes || await digest(bytes) !== d.sha256) throw new Error('下载字节或 SHA-256 不符，未交给浏览器保存。');
      if (!owned(owner) || result !== value || controller.signal.aborted || !sameInstance()) return;
      if (receive) {
        // Release the fetch lock before the destination's normal form guards run.
        downloadController = null; transferring = true;
        const current = (): boolean => owned(owner) && result === value && !controller.signal.aborted && sameInstance();
        try {
          const focusDestination = await receive(new File([bytes], 'prepared.wav', { type: 'audio/wav' }), current);
          if (current()) { handoffCloses++; dialog.close(); focusDestination?.(); }
        } finally { transferring = false; signal(); }
        return;
      }
      const url = URL.createObjectURL(new Blob([bytes], { type: d.mediaType })); objectUrls.add(url);
      const link = node('a'); link.href = url; link.download = d.filename; link.click();
      text = `已核验 ${d.filename} 并交给浏览器下载。请自行确认本机保存位置；这不代表文件已保存。`; update();
    } catch (error) { if (owned(owner) && !controller.signal.aborted) { text = (error as Error).message; update(); } }
    finally { if (downloadController === controller) { downloadController = null; signal(); } }
  }
  entry.addEventListener('click', () => {
    if (dialog.open || entry.disabled) return;
    invalidate(); if (unfinished()) restoreFields(); dialog.showModal(); update(); file.focus();
  });
  close.addEventListener('click', () => dialog.close());
  dialog.addEventListener('close', () => { const handedOff = handoffCloses > 0; if (handedOff) handoffCloses--; if (dialog.open) return; invalidate(); text = unfinished() ? '关闭没有取消操作；重新打开后可查询原结果。' : ''; signal(); if (!handedOff) entry.focus(); });
  dialog.addEventListener('cancel', () => { invalidate(); });
  for (const input of [file, license, start, target]) input.addEventListener(input === file || input === target ? 'change' : 'input', () => { invalidate(); text = ''; signal(); });
  ack.checked = false; ack.addEventListener('change', () => { if (!ack.checked) { generation++; result = null; resultPanel.replaceChildren(); resultPanel.hidden = true; releaseDownloads(); } signal(); });
  form.addEventListener('submit', event => { event.preventDefault(); void prepare(); });
  check.addEventListener('click', () => { if (working || !pending?.operationId || !sameInstance() || !dialog.open) return; invalidate(); restoreFields(); void poll(pending, generation); });
  // A restore POST may also be uncertain. Its explicit retry uses the frozen
  // catalog identity, never substitutes a new candidate or starts conversion.
  retryRestore.addEventListener('click', () => { if (!dialog.open || working || !pending || pending.kind !== 'restore-preparation' || pending.operationId || !sameInstance() || !allowed()) return; void send(pending, generation); });
  window.addEventListener('pagehide', () => { invalidate(); file.value = ''; if (dialog.open) dialog.close(); });
  window.addEventListener('popstate', () => { invalidate(); if (dialog.open) dialog.close(); });
  window.addEventListener('beforeunload', event => { if (unfinished() || working) { event.preventDefault(); event.returnValue = ''; } });
  if (pending) restoreFields(); update();
  return { update, busy: () => working || downloadController !== null || (unfinished() && sameInstance()), isOpen: () => dialog.open };
}
