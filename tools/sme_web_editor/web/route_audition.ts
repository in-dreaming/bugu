import type { Artifact, DraftV3, GraphEdge, SessionSnapshot } from '../contracts.ts';

export interface RouteAuditionModel { session: SessionSnapshot | null; enabled: boolean; disabled: boolean }
export type AuditionMode = 'default' | 'custom';
export interface AuditionSelection { mode: AuditionMode; stateIds: string[]; edgeIds: string[]; sourceSha256: string; policySha256: string }
export interface RouteBookmark { name: string; stateIds: string[]; edgeIds: string[] }
const MAX_BOOKMARKS = 4;
export const ROUTE_NOTEBOOK_BYTES = 32 * 1024;
const ROUTE_HASH = /^[a-f0-9]{64}$/;
const sameRoute = (a: string[], b: string[]): boolean => a.length === b.length && a.every((id, i) => id === b[i]);
export function auditionGraph(session: SessionSnapshot | null): DraftV3 | null {
  const draft = session?.draft;
  return draft?.schema === 'bugu.sme.web-draft/v3' && !draft.stinger_overlay && !draft.fixed_sidechain ? draft : null;
}
/** Resolve occurrences, never deduplicate a cycle or synthesize a missing hop. */
export function auditionEdges(draft: DraftV3, stateIds: string[]): GraphEdge[] | null {
  if (stateIds.length < 1 || stateIds.length > 9 || stateIds[0] !== draft.initial_state
    || stateIds.some(id => typeof id !== 'string' || draft.states.filter(state => state.id === id).length !== 1)) return null;
  const edges: GraphEdge[] = [];
  for (let i = 1; i < stateIds.length; i++) {
    const matches = draft.edges.filter(edge => edge.from === stateIds[i - 1] && edge.to === stateIds[i]);
    if (matches.length !== 1) return null;
    edges.push(matches[0]);
  }
  return edges;
}
/** Stable compatibility, not source equivalence or proof of an old audition.
 * Deliberately excludes owners, revisions, media, gains, layout and Cue ticks. */
function notebookGraph(draft: DraftV3) {
  if (draft.schema !== 'bugu.sme.web-draft/v3' || draft.fixed_meter!==undefined || draft.fixed_meter_edit!==undefined || draft.stinger_overlay || draft.fixed_sidechain
    || !ROUTE_HASH.test(draft.draft_sha256) || !ROUTE_HASH.test(draft.policy_sha256)) throw Error('当前项目不支持路线册。');
  return {
    policySha256: draft.policy_sha256, initialState: draft.initial_state,
    states: draft.states.map(state => ({ id: state.id, segmentId: state.segment_id })),
    edges: draft.edges.map(edge => ({ id: edge.id, from: edge.from, to: edge.to })),
    constantTempo: draft.constant_tempo ?? null,
    cueProfile: draft.cue_timing ? {
      schema: draft.cue_timing.schema, sampleRate: draft.cue_timing.sample_rate, ppq: draft.cue_timing.ppq,
      bpm: draft.cue_timing.bpm, framesPerTick: draft.cue_timing.frames_per_tick,
      minTick: draft.cue_timing.min_tick, maxTick: draft.cue_timing.max_tick,
      states: draft.cue_timing.states.map(cue => ({ state: cue.state, segment: cue.segment, cue: cue.cue })),
    } : null,
  };
}
export interface RouteNotebook {
  schema: 'bugu.sme.route-notebook/v1'; originSourceSha256: string;
  graph: ReturnType<typeof notebookGraph>; routes: RouteBookmark[];
}
const notebookObject = (value: unknown): value is Record<string, unknown> => value !== null && typeof value === 'object' && !Array.isArray(value);
const notebookKeys = (value: Record<string, unknown>, keys: string[]): boolean => Object.keys(value).length === keys.length && keys.every(key => Object.hasOwn(value, key));
/** Walk only the small expected shape; untrusted nesting never drives recursion. */
function notebookEqual(value: unknown, expected: unknown): boolean {
  if (Array.isArray(expected)) return Array.isArray(value) && value.length === expected.length && expected.every((item, i) => notebookEqual(value[i], item));
  if (notebookObject(expected)) return notebookObject(value) && notebookKeys(value, Object.keys(expected)) && Object.entries(expected).every(([key, item]) => notebookEqual(value[key], item));
  return value === expected;
}
function notebookRoutes(value: unknown, draft: DraftV3): RouteBookmark[] {
  if (!Array.isArray(value) || value.length < 1 || value.length > MAX_BOOKMARKS) throw Error('路线册须有 1–4 条路线。');
  const names = new Set<string>(), paths = new Set<string>();
  return value.map(route => {
    if (!notebookObject(route) || !notebookKeys(route, ['name', 'stateIds', 'edgeIds'])
      || typeof route.name !== 'string' || !route.name || route.name.trim() !== route.name || route.name.length > 48
      || /[\u0000-\u001f\u007f-\u009f\ud800-\udfff]/u.test(route.name)
      || !Array.isArray(route.stateIds) || !Array.isArray(route.edgeIds)) throw Error('路线名称或字段无效。');
    const edges = auditionEdges(draft, route.stateIds);
    if (!edges || !sameRoute(route.edgeIds, edges.map(edge => edge.id))) throw Error('路线必须从当前初始状态开始，经真实有向边，最多 8 跳。');
    const path = JSON.stringify(route.stateIds);
    if (names.has(route.name) || paths.has(path)) throw Error('路线册内不能有重复名称或重复路径。');
    names.add(route.name); paths.add(path);
    return { name: route.name, stateIds: [...route.stateIds], edgeIds: edges.map(edge => edge.id) };
  });
}
export function readRouteNotebook(text: string, draft: DraftV3): RouteNotebook {
  if (typeof text !== 'string' || new TextEncoder().encode(text).length > ROUTE_NOTEBOOK_BYTES) throw Error('路线册不得超过 32 KiB。');
  let value: unknown;
  try { value = JSON.parse(text); } catch { throw Error('无法读取路线册 JSON。'); }
  if (!notebookObject(value) || !notebookKeys(value, ['schema', 'originSourceSha256', 'graph', 'routes'])
    || value.schema !== 'bugu.sme.route-notebook/v1' || typeof value.originSourceSha256 !== 'string' || !ROUTE_HASH.test(value.originSourceSha256)) throw Error('不支持此路线册版本或字段。');
  const graph = notebookGraph(draft);
  if (!notebookEqual(value.graph, graph)) throw Error('路线册的图结构、初始状态、策略或速度/Cue 类型与当前项目不匹配。');
  return { schema: 'bugu.sme.route-notebook/v1', originSourceSha256: value.originSourceSha256, graph, routes: notebookRoutes(value.routes, draft) };
}
export function writeRouteNotebook(draft: DraftV3, routes: RouteBookmark[]): string {
  const text = JSON.stringify({ schema: 'bugu.sme.route-notebook/v1', originSourceSha256: draft.draft_sha256, graph: notebookGraph(draft), routes: notebookRoutes(routes, draft) }, null, 2) + '\n';
  readRouteNotebook(text, draft);
  return text;
}
/** Append atomically, skip exact duplicates, never rename, truncate or overwrite. */
export function mergeRouteNotebook(existing: RouteBookmark[], incoming: RouteBookmark[]): RouteBookmark[] {
  const merged = existing.map(route => ({ name: route.name, stateIds: [...route.stateIds], edgeIds: [...route.edgeIds] }));
  for (const route of incoming) {
    const name = merged.find(item => item.name === route.name), path = merged.find(item => sameRoute(item.stateIds, route.stateIds));
    if (name && name === path && sameRoute(name.edgeIds, route.edgeIds)) continue;
    if (name || path) throw Error('书签名称或路径与现有书签冲突；不会覆盖。请先移除冲突书签，再重新导入。');
    merged.push({ name: route.name, stateIds: [...route.stateIds], edgeIds: [...route.edgeIds] });
  }
  if (merged.length > MAX_BOOKMARKS) throw Error('合并后超过 4 条书签；没有导入任何路线。请先移除不需要的书签。');
  return merged;
}
function routeDocumentIdentity(session: SessionSnapshot | null): string {
  if (!session) return '';
  return JSON.stringify([session.id, session.projectId, session.revision, session.actionCount, session.generation, session.saved, session.draft]);
}
/** A listening choice may survive edits, but never move to another saved owner
 * or be silently rebased onto a changed graph. Array order is intentional. */
function routeWorkingCopyIdentity(session: SessionSnapshot | null): string {
  const draft = auditionGraph(session);
  if (!session?.id || !session.projectId || !draft
    || ![draft.base_project_sha256, draft.policy_sha256, draft.authority_sha256].every(hash => typeof hash === 'string' && ROUTE_HASH.test(hash))
    || !Number.isSafeInteger(draft.saved_revision) || draft.saved_revision < 1) return '';
  return JSON.stringify([session.id, session.projectId, session.generation, draft.generation,
    draft.base_project_sha256, draft.policy_sha256, draft.authority_sha256, draft.saved_revision,
    draft.constant_tempo ?? null, draft.constant_tempo_edit ?? null, draft.fixed_meter??null,draft.fixed_meter_edit??null,
    draft.cue_timing ? [draft.cue_timing.schema, draft.cue_timing.sample_rate, draft.cue_timing.ppq, draft.cue_timing.bpm,
      draft.cue_timing.frames_per_tick, draft.cue_timing.min_tick, draft.cue_timing.max_tick,
      draft.cue_timing.states.map(cue => [cue.state, cue.segment, cue.cue])] : null,
    draft.initial_state, draft.states.map(state => [state.id, state.segment_id]),
    draft.edges.map(edge => [edge.id, edge.from, edge.to])]);
}
/** View state and explicit local notebook files only. No automatic storage,
 * uploads, draft mutation, native commands or history actions. */
export class RouteAudition {
  private model: RouteAuditionModel = { session: null, enabled: false, disabled: true };
  private identity = '';
  private workingCopyIdentity = '';
  private sessionRevision = -1;
  private documentRevision = -1;
  private mode: AuditionMode = 'default';
  private stateIds: string[] = [];
  private retainedAfterEdit = false;
  private epoch = 0;
  // UI-only shelf changes invalidate detached controls, not audio ownership.
  private controlEpoch = 0;
  private bookmarkRevision = 0;
  private bookmarks: RouteBookmark[] = [];
  private notebookPreview: RouteNotebook | null = null;
  private notebookNotice = '';
  private notebookReadEpoch = 0;
  private destroyed = false;
  private viewKey = '';
  private controls: (HTMLButtonElement | HTMLSelectElement | HTMLInputElement)[] = [];
  private container: HTMLElement;
  private changed: () => void;
  constructor(container: HTMLElement, changed: () => void) { this.container = container; this.changed = changed; }
  update(model: RouteAuditionModel): boolean {
    if (this.destroyed) return false;
    const identity = routeDocumentIdentity(model.session);
    const workingCopyIdentity = routeWorkingCopyIdentity(model.session);
    // The return value invalidates audio ownership, not just the route choice.
    const changed = identity !== this.identity || (this.model.enabled && !model.enabled);
    if (changed || (model.disabled && !this.model.disabled) || !model.enabled) this.clearNotebook();
    const previous = this.selection(), draft = auditionGraph(model.session);
    const retainedEdges = draft && previous && auditionEdges(draft, this.stateIds);
    const keepWorkingCopy = this.model.enabled && model.enabled
      && workingCopyIdentity !== '' && workingCopyIdentity === this.workingCopyIdentity
      && Boolean(model.session && model.session.revision >= this.sessionRevision
        && model.session.draft.document_revision >= this.documentRevision);
    const keepChoice = this.mode === 'custom' && keepWorkingCopy
      && Boolean(previous && retainedEdges && sameRoute(previous.edgeIds, retainedEdges.map(edge => edge.id)));
    if (!keepWorkingCopy || !draft || this.bookmarks.some(bookmark => {
      const edges = auditionEdges(draft, bookmark.stateIds);
      return !edges || !sameRoute(bookmark.edgeIds, edges.map(edge => edge.id));
    })) this.clearBookmarks();
    this.model = model;
    this.workingCopyIdentity = workingCopyIdentity;
    this.sessionRevision = model.session?.revision ?? -1;
    this.documentRevision = model.session?.draft.document_revision ?? -1;
    if (changed) {
      this.identity = identity; this.epoch++;
      this.retainedAfterEdit = keepChoice;
      if (!keepChoice) { this.mode = 'default'; this.stateIds = []; }
    }
    this.render();
    return changed;
  }
  /** Force invalidation on close/reopen/recovery, including an otherwise equal snapshot. */
  reset(): void { if (!this.destroyed) { this.mode = 'default'; this.stateIds = []; this.retainedAfterEdit = false; this.clearBookmarks(); this.clearNotebook(); this.epoch++; this.render(); } }
  fingerprint(): string { return JSON.stringify([this.identity, this.epoch, this.selection()]); }
  selection(): AuditionSelection | null {
    const draft = auditionGraph(this.model.session);
    if (!draft) return null;
    const states = this.mode === 'custom' ? this.stateIds : draft.route.state_ids;
    const edges = auditionEdges(draft, states);
    if (!edges || (this.mode === 'default' && !sameRoute(edges.map(edge => edge.id), draft.route.edge_ids))) return null;
    return { mode: this.mode, stateIds: [...states], edgeIds: edges.map(edge => edge.id), sourceSha256: draft.draft_sha256, policySha256: draft.policy_sha256 };
  }
  request(): { stateIds: string[]; expectedSourceSha256: string; expectedPolicySha256: string } | undefined {
    const selected = this.selection();
    if (!selected || selected.mode !== 'custom' || !this.model.enabled) return undefined;
    return { stateIds: [...selected.stateIds], expectedSourceSha256: selected.sourceSha256, expectedPolicySha256: selected.policySha256 };
  }
  canBuild(): boolean { return !auditionGraph(this.model.session) || (!this.model.enabled && this.mode === 'default') || Boolean(this.selection()); }
  matches(artifact: Artifact): boolean {
    const draft = auditionGraph(this.model.session), selected = this.selection(), route = artifact.routeAudition;
    if (!draft) return !route;
    // Older servers may retain the pre-route default build protocol. Never accept
    // an unidentified artifact when this server advertises route-aware builds.
    if (!route) return !this.model.enabled && this.mode === 'default';
    if (!selected || route.schema !== 'bugu.sme.route-audition/v1' || route.mode !== selected.mode
      || !Array.isArray(route.stateIds) || !Array.isArray(route.edgeIds)
      || !sameRoute(route.stateIds, selected.stateIds) || !sameRoute(route.edgeIds, selected.edgeIds)
      || route.sourceSha256 !== selected.sourceSha256 || route.policySha256 !== selected.policySha256
      || ![route.sourceSha256, route.policySha256, route.scriptSha256, route.provenanceSha256, route.routeBindingSha256, route.planSha256].every(hash => typeof hash === 'string' && ROUTE_HASH.test(hash))
      || !Number.isSafeInteger(route.stopAtFrame) || route.stopAtFrame < 51200 || route.stopAtFrame >= 1048576) return false;
    return selected.mode !== 'default' || (route.scriptSha256 === draft.script_sha256 && route.provenanceSha256 === draft.provenance_sha256 && route.routeBindingSha256 === draft.route_binding_sha256);
  }
  destroy(): void { this.destroyed = true; this.epoch++; this.controlEpoch++; this.clearBookmarks(); this.clearNotebook(); this.controls = []; this.container.replaceChildren(); }
  private clearBookmarks(): void { if (this.bookmarks.length) { this.bookmarks = []; this.bookmarkRevision++; } }
  private clearNotebook(): void {
    this.notebookReadEpoch++;
    if (this.notebookPreview || this.notebookNotice) { this.notebookPreview = null; this.notebookNotice = ''; this.bookmarkRevision++; }
  }
  private async loadNotebook(file: File, binding: number): Promise<void> {
    if (this.destroyed || binding !== this.controlEpoch || this.model.disabled || !this.model.enabled || !this.workingCopyIdentity) return;
    this.clearNotebook(); this.notebookNotice = '正在本地读取路线册；尚未导入。'; this.bookmarkRevision++; this.render();
    const readEpoch = this.notebookReadEpoch, owner = this.controlEpoch, identity = this.identity;
    const owns = () => !this.destroyed && readEpoch === this.notebookReadEpoch && owner === this.controlEpoch && identity === this.identity && !this.model.disabled && this.model.enabled;
    try {
      if (!Number.isSafeInteger(file.size) || file.size < 1 || file.size > ROUTE_NOTEBOOK_BYTES) throw Error('请选择不超过 32 KiB 的路线册 JSON 文件。');
      const text = await file.text();
      if (!owns()) return;
      const draft = auditionGraph(this.model.session)!;
      const notebook = readRouteNotebook(text, draft);
      const merged = mergeRouteNotebook(this.bookmarks, notebook.routes);
      this.notebookPreview = notebook;
      this.notebookNotice = merged.length === this.bookmarks.length ? '所有路线已存在，无需重复导入。' : `核对下列 ${notebook.routes.length} 条路线；确认后新增 ${merged.length - this.bookmarks.length} 条书签。`;
    } catch (error) {
      if (!owns()) return;
      this.notebookPreview = null;
      this.notebookNotice = error instanceof Error ? error.message : '路线册读取失败；没有导入。';
    }
    if (owns()) { this.bookmarkRevision++; this.render(); }
  }
  private change(binding: number, action: () => void, focusId = '', selectionChanged = true): void {
    if (this.destroyed || binding !== this.controlEpoch || this.model.disabled || !this.model.enabled || !auditionGraph(this.model.session)) return;
    this.clearNotebook();
    action();
    if (selectionChanged) { this.retainedAfterEdit = false; this.epoch++; } else this.bookmarkRevision++;
    this.render();
    if (selectionChanged) this.changed();
    if (focusId) {
      const preferred = document.getElementById(focusId) as HTMLButtonElement | HTMLSelectElement | HTMLInputElement | null;
      const fallback = document.getElementById('route-audition-remove') as HTMLButtonElement | null;
      const target = preferred && !preferred.disabled ? preferred : fallback && !fallback.disabled ? fallback : document.getElementById('route-audition-mode');
      target?.focus?.();
    }
  }
  private render(): void {
    const draft = auditionGraph(this.model.session);
    this.container.hidden = !draft;
    if (!draft) { this.viewKey = ''; this.controls = []; this.container.replaceChildren(); return; }
    const selected = this.selection();
    const key = JSON.stringify([this.identity, this.epoch, this.bookmarkRevision, this.model.enabled]);
    if (key !== this.viewKey) {
      this.viewKey = key;
      this.controls = [];
      const make = <K extends keyof HTMLElementTagNameMap>(tag: K, id = '', text = ''): HTMLElementTagNameMap[K] => {
        const item = document.createElement(tag); if (id) item.id = id; if (text) item.textContent = text; return item;
      };
      const button = (id: string, text: string, action: () => void, blocked = false): HTMLButtonElement => {
        const item = make('button', id, text); item.type = 'button'; item.className = 'button small'; item.dataset.routeBlocked = String(blocked);
        item.addEventListener('click', () => { if (!item.disabled) this.change(binding, action, id === 'route-audition-default' ? 'route-audition-mode' : id === 'route-audition-reset' ? 'route-audition-next' : id); }); this.controls.push(item); return item;
      };
      const binding = ++this.controlEpoch;
      const heading = make('div'); heading.className = 'panel-heading';
      heading.append(make('h2', 'route-audition-heading', '离线路线试听'), make('span', '', 'V3 · TEMPORARY ROUTE'));
      const intro = make('p', 'route-audition-hint', '临时选择这一次 WAV 的路径，不改源码、引擎默认路线或撤销历史，也不会随项目保存。同一工作副本中调增益、音轨、布局或出口 Cue 后保留路线，但须重新生成试听。结构、初始状态、策略或保存起点变化后恢复默认。每次从初始状态开始；允许重复经过状态与边，最多 8 跳。'); intro.className = 'muted';
      const toolbar = make('div'); toolbar.className = 'route-audition-toolbar';
      const mode = make('select', 'route-audition-mode'); mode.setAttribute('aria-describedby', 'route-audition-hint');
      for (const [value, text] of [['default', '引擎默认路线'], ['custom', '自定义路线']]) { const option = make('option', '', text); option.value = value; mode.append(option); }
      mode.value = this.mode;
      mode.addEventListener('change', () => {
        if (mode.disabled || mode.value === this.mode || (mode.value !== 'default' && mode.value !== 'custom')) return;
        const next = mode.value as AuditionMode;
        this.change(binding, () => { this.mode = next; this.stateIds = next === 'custom' ? [draft.initial_state] : []; }, 'route-audition-mode');
      });
      this.controls.push(mode);
      const label = make('label', '', '试听模式'); label.htmlFor = mode.id;
      toolbar.append(label, mode, button('route-audition-default', '恢复默认路线', () => { this.mode = 'default'; this.stateIds = []; }, this.mode === 'default'));
      const path = make('ol', 'route-audition-path'); path.className = 'route-audition-path'; path.setAttribute('aria-label', '本次试听的有序状态与边');
      for (const [index, id] of (selected?.stateIds || []).entries()) {
        const state = draft.states.find(item => item.id === id)!;
        const entry = make('li');
        entry.append(make('strong', '', `${index + 1}. ${state.name || id} · ${id}${index === 0 ? '（固定初始状态）' : ''}`));
        if (index < selected!.edgeIds.length) {
          const cue = draft.cue_timing?.states.find(item => item.state === id);
          entry.append(make('span', '', `经边 ${selected!.edgeIds[index]} → ${selected!.stateIds[index + 1]} · 离开此状态：${cue ? `Cue ${cue.cue}，${cue.tick} tick / ${cue.frame} 帧` : `固定出口 ${draft.fixed_meter?.bar_frames ?? draft.constant_tempo?.bar_frames ?? 96000} 帧`}`));
        } else entry.append(make('span', '', '终点：固定有界试听窗口后显式 Stop；不使用终点的出口 Cue。'));
        path.append(entry);
      }
      const summary = make('p', 'route-audition-summary', selected ? `${selected.stateIds.length - 1} / 8 跳 · 唯一经过 ${new Set(selected.edgeIds).size} / ${draft.edges.length} 条边（不是全图覆盖承诺）` : '路线无效：初始状态或某一跳缺少唯一的真实有向边。');
      summary.className = 'route-audition-summary'; summary.setAttribute('aria-live', 'polite');
      const terminal = selected?.stateIds.at(-1), outgoing = draft.edges.filter(edge => edge.from === terminal);
      const atLimit = Boolean(selected && selected.edgeIds.length >= 8);
      const status = make('p', 'route-audition-status', !this.model.enabled ? '本机未启用自定义路线构建。仍可使用原有默认路线构建。'
        : !selected ? '缺少有效路径，不会自动补齐或替换为默认路线。'
        : this.mode === 'default' ? '按引擎返回的默认路线构建。切换到自定义后，从初始状态重新选择。'
        : atLimit ? '已到 8 跳上限。可移除末步，或在这里构建并停止。'
        : !outgoing.length ? '当前终点没有出边（汇点）。可直接构建，也可移除末步。'
        : selected.edgeIds.length === 0 ? '尚未追加任何跳转。可以直接构建初始状态的零跳试听，或选择一条出边。'
        : '可在当前中间状态结束试听，或选择下一条真实出边。');
      status.className = 'muted'; status.setAttribute('aria-live', 'polite');
      if (this.retainedAfterEdit) status.textContent = `自定义路线已沿用至当前工作副本；编辑前的试听不会沿用。${status.textContent}`;
      const form = make('form', 'route-audition-form'); form.className = 'route-audition-toolbar';
      const next = make('select', 'route-audition-next'); next.setAttribute('aria-describedby', 'route-audition-status');
      const placeholder = make('option', '', '选择当前终点的一条出边'); placeholder.value = ''; next.append(placeholder);
      for (const edge of outgoing) { const to = draft.states.find(state => state.id === edge.to); const option = make('option', '', `${edge.id} → ${to?.name || edge.to} · ${edge.to}`); option.value = edge.id; next.append(option); }
      next.value = ''; next.dataset.routeBlocked = String(this.mode !== 'custom' || atLimit || !outgoing.length || !selected); this.controls.push(next);
      const nextLabel = make('label', '', '下一跳'); nextLabel.htmlFor = next.id;
      const append = make('button', 'route-audition-append', '追加一跳'); append.type = 'submit'; append.className = 'button accent'; append.dataset.routeBlocked = next.dataset.routeBlocked; this.controls.push(append);
      form.addEventListener('submit', event => {
        event.preventDefault();
        if (this.destroyed || binding !== this.controlEpoch || this.model.disabled || !this.model.enabled || append.disabled || this.mode !== 'custom' || !selected || atLimit) return;
        const edge = outgoing.find(item => item.id === next.value);
        if (!edge || edge.from !== this.stateIds.at(-1)) { status.textContent = '请选择当前终点的一条真实出边；未追加任何状态。'; return; }
        this.change(binding, () => { this.stateIds = [...this.stateIds, edge.to]; }, 'route-audition-next');
      });
      form.append(nextLabel, next, append,
        button('route-audition-remove', '移除末步', () => { if (this.mode === 'custom' && this.stateIds.length > 1) this.stateIds = this.stateIds.slice(0, -1); }, this.mode !== 'custom' || !selected?.edgeIds.length),
        button('route-audition-reset', '重置到初始状态', () => { this.mode = 'custom'; this.stateIds = [draft.initial_state]; }, this.mode !== 'custom' || !selected?.edgeIds.length));
      const timing = make('p', 'route-audition-timing', '每次离开状态时使用该状态的出口时间。终点仅保留有界试听窗口，再由原生引擎显式停止；Stop 请求帧不是 WAV 总时长或实际停止帧。'); timing.className = 'muted tiny';
      const bookmarks = make('section', 'route-bookmarks'); bookmarks.setAttribute('aria-labelledby', 'route-bookmarks-heading');
      bookmarks.append(make('h3', 'route-bookmarks-heading', `临时路线书签 · ${this.bookmarks.length} / ${MAX_BOOKMARKS}`));
      const bookmarkHint = make('p', 'route-bookmarks-hint', '收藏当前自定义路径，方便比较不同分支。只记住路线，不保存音频；选用后请重新生成试听。书签仅留在当前工作副本，结构或保存起点变化、关闭、恢复与刷新页面都会清空。离开前可下载路线册，之后手动导入到兼容项目；路线册不随项目 ZIP 保存。'); bookmarkHint.className = 'muted tiny';
      const bookmarkForm = make('form', 'route-bookmark-form'); bookmarkForm.className = 'route-audition-toolbar';
      const name = make('input', 'route-bookmark-name'); name.type = 'text'; name.maxLength = 48; name.autocomplete = 'off'; name.placeholder = '例如：战斗后直接结束'; name.setAttribute('aria-describedby', 'route-bookmarks-hint route-bookmark-status');
      const duplicate = Boolean(selected && this.bookmarks.some(bookmark => sameRoute(bookmark.stateIds, selected.stateIds)));
      const cannotSave = !this.workingCopyIdentity || this.mode !== 'custom' || !selected || duplicate || this.bookmarks.length >= MAX_BOOKMARKS;
      name.dataset.routeBlocked = String(cannotSave); this.controls.push(name);
      const nameLabel = make('label', '', '书签名称'); nameLabel.htmlFor = name.id;
      const save = make('button', 'route-bookmark-save', '收藏当前路线'); save.type = 'submit'; save.className = 'button small'; save.dataset.routeBlocked = String(cannotSave); this.controls.push(save);
      const bookmarkStatus = make('p', 'route-bookmark-status', !this.model.enabled ? '本机未启用路线书签。'
        : this.mode !== 'custom' ? '先切换到自定义路线；已有书签仍可直接选用。'
        : duplicate ? '这条有序路径已在书签中。'
        : this.bookmarks.length >= MAX_BOOKMARKS ? '最多收藏 4 条路线。移除一条后可继续收藏，不会自动覆盖。'
        : '名称可留空，自动按空闲编号命名；最多 48 字符。收藏不会启动构建或改变正在播放的音频。');
      bookmarkStatus.className = 'muted tiny'; bookmarkStatus.setAttribute('role', 'status'); bookmarkStatus.setAttribute('aria-live', 'polite');
      bookmarkForm.addEventListener('submit', event => {
        event.preventDefault();
        if (this.destroyed || binding !== this.controlEpoch || this.model.disabled || !this.model.enabled || save.disabled || cannotSave || !selected) return;
        let label = name.value.trim();
        if (!label) { let number = 1; while (this.bookmarks.some(bookmark => bookmark.name === `路线 ${number}`)) number++; label = `路线 ${number}`; }
        if (label.length > 48 || /[\u0000-\u001f\u007f-\u009f\ud800-\udfff]/u.test(label)) { bookmarkStatus.textContent = '请输入最多 48 字符的名称，不含控制字符。'; return; }
        if (this.bookmarks.some(bookmark => bookmark.name === label)) { bookmarkStatus.textContent = '已有同名书签，请换一个名称；不会覆盖原路线。'; return; }
        this.change(binding, () => { this.bookmarks.push({ name: label, stateIds: [...selected.stateIds], edgeIds: [...selected.edgeIds] }); }, 'route-audition-next', false);
      });
      bookmarkForm.append(nameLabel, name, save);
      const list = make('ol', 'route-bookmark-list'); list.className = 'route-bookmark-list'; list.setAttribute('aria-label', '当前工作副本的临时路线书签');
      this.bookmarks.forEach((bookmark, index) => {
        const row = make('li');
        const title = make('strong', '', bookmark.name);
        const details = make('p', '', `${bookmark.stateIds.join(' → ')} · ${bookmark.edgeIds.length} 跳`); details.className = 'muted tiny';
        const use = make('button', `route-bookmark-use-${index}`, '选用路线'); use.type = 'button'; use.className = 'button small'; use.setAttribute('aria-label', `选用路线书签：${bookmark.name}`); this.controls.push(use);
        use.addEventListener('click', () => { if (!use.disabled) this.change(binding, () => { this.mode = 'custom'; this.stateIds = [...bookmark.stateIds]; }, use.id); });
        const remove = make('button', `route-bookmark-delete-${index}`, '移除书签'); remove.type = 'button'; remove.className = 'button ghost small'; remove.setAttribute('aria-label', `移除路线书签：${bookmark.name}`); this.controls.push(remove);
        remove.addEventListener('click', () => { if (!remove.disabled) this.change(binding, () => { this.bookmarks.splice(index, 1); }, 'route-bookmark-name', false); });
        row.append(title, details, use, remove); list.append(row);
      });
      bookmarks.append(bookmarkHint, bookmarkForm, bookmarkStatus, list);
      const notebook = make('section', 'route-notebook'); notebook.setAttribute('aria-labelledby', 'route-notebook-heading');
      notebook.append(make('h3', 'route-notebook-heading', '保存与恢复路线册'));
      const notebookHint = make('p', 'route-notebook-hint', '独立 JSON 文件，最多 32 KiB / 4 条路线，只在本页读取，不上传。可在重新打开、另存或继续编辑副本后导入。图结构顺序、初始状态、策略和速度/Cue 类型必须一致。音源、增益、布局和出口 Cue 时间可不同，试听一律使用当前项目，不证明原音频相同。'); notebookHint.className = 'muted tiny';
      const download = make('button', 'route-notebook-export', '下载当前书签路线册'); download.type = 'button'; download.className = 'button small'; download.dataset.routeBlocked = String(!this.workingCopyIdentity || !this.bookmarks.length); this.controls.push(download);
      download.addEventListener('click', () => {
        if (this.destroyed || binding !== this.controlEpoch || download.disabled || this.model.disabled || !this.model.enabled) return;
        let url: string | undefined;
        try {
          const text = writeRouteNotebook(auditionGraph(this.model.session)!, this.bookmarks);
          url = URL.createObjectURL(new Blob([text], { type: 'application/json' }));
          const link = make('a'); link.href = url; link.download = 'bugu-route-notebook.json'; link.click();
          notebookStatus.textContent = '已发起路线册下载。请确认文件已保存；项目包不包含此文件。';
        } catch { notebookStatus.textContent = '无法生成或下载路线册；现有书签保持不变。'; }
        finally { if (url) { const owned = url; setTimeout(() => URL.revokeObjectURL(owned), 0); } }
      });
      const input = make('input', 'route-notebook-file'); input.type = 'file'; input.accept = '.json,application/json'; input.dataset.routeBlocked = String(!this.workingCopyIdentity); input.setAttribute('aria-describedby', 'route-notebook-hint route-notebook-status'); this.controls.push(input);
      const inputLabel = make('label', '', '选择路线册并预览'); inputLabel.htmlFor = input.id;
      input.addEventListener('change', () => {
        if (input.disabled || binding !== this.controlEpoch) return;
        const file = input.files?.[0];
        if (file) void this.loadNotebook(file, binding);
      });
      const notebookStatus = make('p', 'route-notebook-status', this.notebookNotice || '选择文件后先预览，再明确确认；不会自动切换路线或开始试听。'); notebookStatus.className = 'muted tiny'; notebookStatus.setAttribute('role', 'status'); notebookStatus.setAttribute('aria-live', 'polite');
      const preview = this.notebookPreview;
      const previewList = make('ol', 'route-notebook-preview'); previewList.setAttribute('aria-label', '待导入路线预览');
      for (const route of preview?.routes || []) {
        const row = make('li'); row.append(make('strong', '', route.name), make('p', '', `${route.stateIds.join(' → ')} · ${route.edgeIds.length} 跳 · 边：${route.edgeIds.join(' → ') || '无（零跳）'}`)); previewList.append(row);
      }
      const sourceNote = make('p', 'route-notebook-source', preview ? `来源源码 SHA-256：${preview.originSourceSha256}。${preview.originSourceSha256 === draft.draft_sha256 ? '与当前源码相同，但不是媒体或音频核验。' : '与当前源码不同；仅路线结构兼容，必须重新试听当前版本。'}` : ''); sourceNote.className = 'muted tiny';
      const added = preview ? mergeRouteNotebook(this.bookmarks, preview.routes).length - this.bookmarks.length : 0;
      const confirm = make('button', 'route-notebook-import', '确认追加到书签'); confirm.type = 'button'; confirm.className = 'button small accent'; confirm.dataset.routeBlocked = String(!preview || added === 0); this.controls.push(confirm);
      confirm.addEventListener('click', () => {
        if (confirm.disabled || !preview || binding !== this.controlEpoch || this.model.disabled || !this.model.enabled) return;
        // Revalidate the exact preview at the last synchronous admission point.
        try {
          const current = readRouteNotebook(JSON.stringify(preview), auditionGraph(this.model.session)!);
          const merged = mergeRouteNotebook(this.bookmarks, current.routes);
          this.change(binding, () => { this.bookmarks = merged; this.notebookNotice = `已追加 ${added} 条书签。当前路线与音频未切换；选用书签后重新生成试听。`; }, 'route-notebook-file', false);
        } catch { this.change(binding, () => { this.notebookNotice = '当前项目或书签已改变；请重新选择文件并核对。'; }, 'route-notebook-file', false); }
      });
      const cancel = make('button', 'route-notebook-cancel', '取消导入预览'); cancel.type = 'button'; cancel.className = 'button ghost small'; cancel.dataset.routeBlocked = String(!preview && !this.notebookNotice); this.controls.push(cancel);
      cancel.addEventListener('click', () => { if (!cancel.disabled) this.change(binding, () => {}, 'route-notebook-file', false); });
      notebook.append(notebookHint, download, inputLabel, input, notebookStatus, sourceNote, previewList, confirm, cancel);
      bookmarks.append(notebook);
      this.container.replaceChildren(heading, intro, toolbar, path, summary, status, form, timing, bookmarks);
    }
    for (const control of this.controls) control.disabled = this.model.disabled || !this.model.enabled || control.dataset.routeBlocked === 'true';
  }
}
