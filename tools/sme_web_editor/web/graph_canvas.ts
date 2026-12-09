import type { DraftV3, GraphEdge, GraphState } from '../contracts.ts';

/** Canvas coordinates are author metadata. Only the caller may persist a move. */
export interface GraphPoint { x: number; y: number }
export interface GraphCanvasModel {
  draft: DraftV3;
  positions?: Readonly<Record<string, GraphPoint>>;
  disabled: boolean;
  /** Caller verifies the native constant-tempo arrangement marker and profile. */
  structureEditable?: boolean;
  /** Explicit native capability; false leaves graph selection/edge editing available. */
  layoutEditable?: boolean;
  selectedStateId?: string | null;
  selectedEdgeId?: string | null;
  /** Supply the session/revision identity to cancel interactions when ownership changes. */
  contextKey?: string;
}
type Intent = void | Promise<void>;
export interface GraphCanvasCallbacks {
  selectState(id: string): Intent;
  selectEdge(id: string): Intent;
  moveNode(stateId: string, x: number, y: number): Intent;
  connect(from: string, to: string): Intent;
  retarget(edgeId: string, from: string, to: string): Intent;
  /** Open the caller's bound confirmation form; these never submit an edit. */
  requestSplit?(stateId: string): Intent;
  requestMerge?(stateId: string): Intent;
  requestRemoveEdge?(edgeId: string): Intent;
}
export interface GraphCanvasHandle { update(model: GraphCanvasModel): void; destroy(): void }
export const GRAPH_CANVAS = Object.freeze({ nodeWidth: 216, nodeHeight: 132, padding: 48, maxCoordinate: 4096, keyStep: 8 });
export const GRAPH_VIEWPORT = Object.freeze({ minZoom: .05, maxZoom: 2, fitPadding: 24, panStep: 48 });
const ZOOM_STEPS = [.05, .1, .15, .25, .5, .75, 1, 1.25, 1.5, 2];
export interface GraphBounds { left: number; top: number; width: number; height: number }
export function clampGraphZoom(zoom: number): number {
  return Number.isFinite(zoom) ? Math.max(GRAPH_VIEWPORT.minZoom, Math.min(GRAPH_VIEWPORT.maxZoom, zoom)) : 1;
}
/** Camera values never enter authored metadata, history, or command callbacks. */
export function graphZoomScroll(scroll: GraphPoint, anchor: GraphPoint, before: number, after: number): GraphPoint {
  const ratio = clampGraphZoom(after) / clampGraphZoom(before);
  return { x: Math.max(0, (scroll.x + anchor.x) * ratio - anchor.x), y: Math.max(0, (scroll.y + anchor.y) * ratio - anchor.y) };
}
export function graphContentBounds(points: Iterable<GraphPoint>): GraphBounds {
  const values = [...points].map(clampGraphPoint);
  if (!values.length) return { left: 0, top: 0, width: 960, height: 410 };
  // Include surrounding curves and labels as well as node rectangles.
  const left = Math.max(0, Math.min(...values.map(p => p.x)) + GRAPH_CANVAS.padding - 80);
  const top = Math.max(0, Math.min(...values.map(p => p.y)) + GRAPH_CANVAS.padding - 80);
  const right = Math.max(...values.map(p => p.x)) + GRAPH_CANVAS.padding + GRAPH_CANVAS.nodeWidth + 80;
  const bottom = Math.max(...values.map(p => p.y)) + GRAPH_CANVAS.padding + GRAPH_CANVAS.nodeHeight + 80;
  return { left, top, width: right - left, height: bottom - top };
}
export function graphFitView(bounds: GraphBounds, size: GraphPoint): { zoom: number; scroll: GraphPoint } {
  const zoom = clampGraphZoom(Math.min(1, Math.max(1, size.x - GRAPH_VIEWPORT.fitPadding * 2) / bounds.width,
    Math.max(1, size.y - GRAPH_VIEWPORT.fitPadding * 2) / bounds.height));
  return { zoom, scroll: { x: Math.max(0, (bounds.left + bounds.width / 2) * zoom - size.x / 2),
    y: Math.max(0, (bounds.top + bounds.height / 2) * zoom - size.y / 2) } };
}

export function clampGraphPoint(point: GraphPoint): GraphPoint {
  const bounded = (value: number): number => Number.isFinite(value) ? Math.max(0, Math.min(GRAPH_CANVAS.maxCoordinate, Math.round(value))) : 0;
  return { x: bounded(point.x), y: bounded(point.y) };
}
/** Missing positions get a deterministic display-only arrangement, never an implicit write. */
export function graphNodePositions(states: readonly Pick<GraphState, 'id'>[], positions: Readonly<Record<string, GraphPoint>> = {}): Map<string, GraphPoint> {
  return new Map(states.map((state, index) => {
    const candidate = Object.prototype.hasOwnProperty.call(positions, state.id) ? positions[state.id] : undefined;
    const fallback = { x: (index % 3) * 300, y: Math.floor(index / 3) * 224 };
    return [state.id, candidate && Number.isFinite(candidate.x) && Number.isFinite(candidate.y) ? clampGraphPoint(candidate) : fallback];
  }));
}
export interface GraphEdgeGeometry { path: string; label: GraphPoint }
/** Rectangle-border anchors and curves make direction visible, including reciprocal edges. */
export function graphEdgeGeometry(from: GraphPoint, to: GraphPoint, reciprocal = false, self = false): GraphEdgeGeometry {
  const { nodeWidth: width, nodeHeight: height, padding } = GRAPH_CANVAS;
  const a = { x: from.x + padding + width / 2, y: from.y + padding + height / 2 };
  const b = { x: to.x + padding + width / 2, y: to.y + padding + height / 2 };
  if (self) {
    const start = { x: a.x + width / 2, y: a.y - 25 }, end = { x: a.x + width / 2, y: a.y + 25 };
    return { path: `M ${start.x} ${start.y} C ${start.x + 70} ${start.y - 70}, ${end.x + 70} ${end.y + 70}, ${end.x} ${end.y}`, label: { x: start.x + 60, y: a.y } };
  }
  const dx = b.x - a.x, dy = b.y - a.y;
  const horizontal = Math.abs(dx) / width >= Math.abs(dy) / height;
  const sign = horizontal ? (dx >= 0 ? 1 : -1) : (dy >= 0 ? 1 : -1);
  const start = { x: a.x + (horizontal ? sign * width / 2 : 0), y: a.y + (horizontal ? 0 : sign * height / 2) };
  const end = { x: b.x - (horizontal ? sign * width / 2 : 0), y: b.y - (horizontal ? 0 : sign * height / 2) };
  const distance = Math.hypot(dx, dy) || 1;
  const bend = reciprocal ? 36 : 0;
  const normal = { x: -dy / distance * bend, y: dx / distance * bend };
  const reach = Math.max(42, Math.min(150, (horizontal ? Math.abs(dx) : Math.abs(dy)) * .42));
  const c1 = { x: start.x + (horizontal ? sign * reach : 0) + normal.x, y: start.y + (horizontal ? 0 : sign * reach) + normal.y };
  const c2 = { x: end.x - (horizontal ? sign * reach : 0) + normal.x, y: end.y - (horizontal ? 0 : sign * reach) + normal.y };
  return {
    path: `M ${start.x} ${start.y} C ${c1.x} ${c1.y}, ${c2.x} ${c2.y}, ${end.x} ${end.y}`,
    label: { x: (start.x + 3 * c1.x + 3 * c2.x + end.x) / 8, y: (start.y + 3 * c1.y + 3 * c2.y + end.y) / 8 },
  };
}

let canvasSequence = 0;
const SVG_NS = 'http://www.w3.org/2000/svg';
interface NodeView { button: HTMLButtonElement; name: HTMLElement; id: HTMLElement; badge: HTMLElement; tracks: HTMLElement }
interface EdgeView { group: SVGGElement; hit: SVGPathElement; line: SVGPathElement; badge: SVGTextElement; button: HTMLButtonElement }
interface Drag { id: string; pointerId: number; start: GraphPoint; point: GraphPoint; client: GraphPoint; scroll: GraphPoint; moved: boolean; button: HTMLButtonElement; identity: string; zoom: number }
interface Pan { pointerId: number; client: GraphPoint; scroll: GraphPoint }

/** Mount once, then update authoritative snapshots; no document-wide handlers or browser persistence. */
export function mountGraphCanvas(container: HTMLElement, initial: GraphCanvasModel, callbacks: GraphCanvasCallbacks): GraphCanvasHandle {
  const doc = container.ownerDocument;
  const uid = `graph-canvas-${++canvasSequence}`;
  const html = <K extends keyof HTMLElementTagNameMap>(tag: K, className = '', text = ''): HTMLElementTagNameMap[K] => {
    const result = doc.createElement(tag); result.className = className; result.textContent = text; return result;
  };
  const svg = <K extends keyof SVGElementTagNameMap>(tag: K): SVGElementTagNameMap[K] => doc.createElementNS(SVG_NS, tag);
  const button = (text: string, className = 'button'): HTMLButtonElement => { const result = html('button', className, text); result.type = 'button'; return result; };
  const section = html('section', 'graph-canvas'); section.setAttribute('aria-labelledby', `${uid}-title`);
  const heading = html('div', 'graph-canvas-heading');
  const headingCopy = html('div'); const title = html('h3', '', '状态画布'); title.id = `${uid}-title`;
  const help = html('p', 'graph-canvas-help', '点击选择状态或连线。拖动状态可保存布局；聚焦状态后按方向键移动，Shift 加速，Esc 取消。'); help.id = `${uid}-help`;
  headingCopy.append(title, help);
  const mode = button('连接状态'); mode.dataset.graphAction = 'connect-mode'; mode.setAttribute('aria-pressed', 'false');
  heading.append(headingCopy, mode);
  const legend = html('div', 'graph-canvas-legend');
  legend.append(html('span', 'graph-canvas-legend-route', '实线箭头 · 默认路线'), html('span', 'graph-canvas-legend-branch', '虚线箭头 · 其他转移'));
  const status = html('p', 'graph-canvas-status', '布局位置由项目保存；拖动结束后提交一次修改。'); status.setAttribute('role', 'status'); status.setAttribute('aria-live', 'polite'); status.setAttribute('aria-atomic', 'true');
  const navigation = html('div', 'graph-canvas-navigation'); navigation.setAttribute('role', 'group'); navigation.setAttribute('aria-label', '画布视图');
  const navButton = (text: string, action: string, title: string): HTMLButtonElement => {
    const control = button(text); control.dataset.graphAction = action; control.title = title; return control;
  };
  const zoomOut = navButton('−', 'zoom-out', '缩小画布（聚焦画布后按 −）'); zoomOut.setAttribute('aria-label', '缩小画布');
  const zoomIn = navButton('+', 'zoom-in', '放大画布（聚焦画布后按 +）'); zoomIn.setAttribute('aria-label', '放大画布');
  const zoomValue = html('output', 'graph-canvas-zoom', '100%'); zoomValue.setAttribute('aria-label', '画布缩放'); zoomValue.setAttribute('aria-live', 'polite');
  const resetView = navButton('100%', 'reset-view', '恢复原始缩放，保留视图中心（0）');
  const fitView = navButton('适合全部', 'fit-view', '在当前窗口显示所有状态（F）');
  const focusView = navButton('定位所选', 'focus-selection', '居中显示选中的状态');
  const navHelp = html('span', 'graph-canvas-navigation-help', '空白拖动平移 · Ctrl/⌘ + 滚轮缩放 · 聚焦画布：方向键平移，+/− 缩放，0 原始，F 全部 · 仅改变视图');
  navHelp.id = `${uid}-navigation-help`;
  navigation.append(zoomOut, zoomValue, zoomIn, resetView, fitView, focusView, navHelp);
  const viewport = html('div', 'graph-canvas-viewport'); viewport.tabIndex = 0; viewport.setAttribute('role', 'region'); viewport.setAttribute('aria-label', '状态图画布，可滚动和缩放'); viewport.setAttribute('aria-describedby', `${help.id} ${navHelp.id}`);
  const extent = html('div', 'graph-canvas-extent');
  const stage = html('div', 'graph-canvas-stage');
  const connections = svg('svg'); connections.classList.add('graph-canvas-lines'); connections.setAttribute('aria-label', '有向状态转移');
  const defs = svg('defs');
  for (const variant of ['normal', 'route', 'selected']) {
    const marker = svg('marker'); marker.id = `${uid}-arrow-${variant}`;
    marker.setAttribute('viewBox', '0 0 10 10'); marker.setAttribute('refX', '9'); marker.setAttribute('refY', '5'); marker.setAttribute('markerWidth', '8'); marker.setAttribute('markerHeight', '8'); marker.setAttribute('orient', 'auto'); marker.setAttribute('markerUnits', 'userSpaceOnUse');
    const arrow = svg('path'); arrow.setAttribute('d', 'M 0 0 L 10 5 L 0 10 z'); arrow.classList.add(`graph-canvas-arrow-${variant}`); marker.append(arrow); defs.append(marker);
  }
  const edgeLayer = svg('g'); connections.append(defs, edgeLayer);
  const nodeLayer = html('div', 'graph-canvas-nodes'); stage.append(connections, nodeLayer); extent.append(stage); viewport.append(extent);
  const inspector = html('div', 'graph-canvas-inspector');
  const selection = html('p', 'graph-canvas-selection', '选择状态可定位、拆分或合并；选择连线可重连或移除。');
  const positionForm = html('form', 'graph-canvas-position-form'); positionForm.hidden = true; positionForm.setAttribute('aria-label', '所选状态位置');
  const input = (axis: string): HTMLInputElement => {
    const result = html('input'); result.type = 'number'; result.min = '0'; result.max = String(GRAPH_CANVAS.maxCoordinate); result.step = '1'; result.required = true; result.id = `${uid}-${axis}`; result.setAttribute('aria-label', `状态 ${axis.toUpperCase()} 坐标`); return result;
  };
  const xInput = input('x'), yInput = input('y');
  const label = (text: string, control: HTMLElement): HTMLLabelElement => { const result = html('label', '', text); result.append(control); return result; };
  const move = button('保存位置'); move.type = 'submit'; positionForm.append(label('X', xInput), label('Y', yInput), move);
  const createForm = html('form', 'graph-canvas-connect-form'); createForm.setAttribute('aria-label', '添加状态转移');
  const createFrom = html('select'), createTo = html('select'); createFrom.setAttribute('aria-label', '新连线起点'); createTo.setAttribute('aria-label', '新连线终点');
  const create = button('添加连线'); create.type = 'submit'; createForm.append(label('起点', createFrom), label('终点', createTo), create);
  const retargetForm = html('form', 'graph-canvas-retarget-form'); retargetForm.hidden = true; retargetForm.setAttribute('aria-label', '重连所选转移');
  const retargetFrom = html('select'), retargetTo = html('select'); retargetFrom.setAttribute('aria-label', '重连起点'); retargetTo.setAttribute('aria-label', '重连终点');
  const retarget = button('重连所选连线'); retarget.type = 'submit'; retargetForm.append(label('起点', retargetFrom), label('终点', retargetTo), retarget);
  const structureActions = html('div', 'graph-canvas-structure-actions');
  const split = button('拆分此状态'), merge = button('合并此叶状态'), removeEdge = button('移除此边');
  split.dataset.graphAction = 'split-state'; merge.dataset.graphAction = 'merge-state'; removeEdge.dataset.graphAction = 'remove-edge';
  const structureHint = html('p', 'graph-canvas-structure-hint'); structureHint.id = `${uid}-structure-hint`;
  for (const action of [split, merge, removeEdge]) action.setAttribute('aria-describedby', structureHint.id);
  structureActions.append(split, merge, removeEdge);
  inspector.append(selection, positionForm, retargetForm, structureActions, structureHint);
  const controls = html('details', 'graph-canvas-controls'); controls.open = true;
  controls.append(html('summary', '', '连线与键盘操作'), createForm);
  const edgeList = html('div', 'graph-canvas-edge-list'); edgeList.setAttribute('role', 'group'); edgeList.setAttribute('aria-label', '选择状态转移'); controls.append(edgeList);
  section.append(heading, legend, status, navigation, viewport, inspector, controls); container.append(section);

  let model = initial;
  let identity = '';
  let positions = new Map<string, GraphPoint>();
  let selectedState: string | null = initial.selectedStateId ?? null;
  let selectedEdge: string | null = initial.selectedEdgeId ?? null;
  let connecting = false;
  let connectSource: string | null = null;
  let drag: Drag | null = null;
  let pan: Pan | null = null;
  let zoom = 1;
  let stageSize = { x: 960, y: 410 };
  let busy = false;
  let destroyed = false;
  let suppressClick: string | null = null;
  let lastStateOptions = '';
  let inspectorBinding = '';
  let pendingIdentity = '';
  let pendingConfirmation = false;
  const nodes = new Map<string, NodeView>(), edges = new Map<string, EdgeView>();
  const tempoReadonly = (): boolean => Boolean(model.draft.constant_tempo) && model.structureEditable !== true;
  const blocked = (): boolean => model.disabled || tempoReadonly() || busy || destroyed;
  const stateName = (id: string): string => model.draft.states.find(state => state.id === id)?.name || id;
  const announce = (message: string): void => { status.textContent = message; };
  const draftIdentity = (value: GraphCanvasModel): string => JSON.stringify([value.contextKey || '', value.structureEditable === true, value.layoutEditable === true, value.draft.document_revision, value.draft.draft_sha256, value.draft.policy_sha256, value.draft.states.map(state => state.id), value.draft.edges, value.positions]);
  function authoritativeStatus(): string {
    if (tempoReadonly()) return '恒定速度项目的状态结构与布局只读；平移与缩放只改变当前视图。';
    if (model.layoutEditable !== true) return '当前 V3 工具未提供位置编辑能力；仅显示默认排列，连线和结构编辑仍使用现有工具。';
    const saved = model.draft.states.every(state => Object.prototype.hasOwnProperty.call(model.positions || {}, state.id));
    return saved ? '已显示项目保存的状态、连线与布局。' : '未保存位置的状态使用默认排列；移动后通过引擎保存，默认排列不会自动写入项目。';
  }
  function invoke(intent: () => Intent, message: string, confirmation = false): void {
    if (blocked()) return;
    busy = true; pendingIdentity = identity; pendingConfirmation = confirmation; announce(message); syncControls();
    let result: Intent;
    try { result = intent(); }
    catch (error) { settleIntent(error); return; }
    Promise.resolve(result).then(() => settleIntent(), error => settleIntent(error));
  }
  function settleIntent(error?: unknown): void {
    if (destroyed) return;
    busy = false;
    // Always render the latest authoritative positions, including after rejection.
    positions = graphNodePositions(model.draft.states, model.positions); inspectorBinding = ''; draw(); syncSelection();
    if (error && pendingIdentity === identity) announce(`未应用修改：${error instanceof Error ? error.message : String(error)}`);
    else if (pendingIdentity !== identity) announce(authoritativeStatus());
    else if (!pendingConfirmation) announce(model.disabled ? '操作结果尚未确认，仍显示项目当前的位置与连线。' : '画布保持项目确认的位置与连线。请查看操作结果提示。');
  }
  function reportSelection(intent: () => Intent): void {
    try { Promise.resolve(intent()).catch(error => { if (!destroyed) announce(`选择未同步：${error instanceof Error ? error.message : String(error)}`); }); }
    catch (error) { announce(`选择未同步：${error instanceof Error ? error.message : String(error)}`); }
  }
  function setSelectedState(id: string): void {
    if (!nodes.has(id) || destroyed) return;
    selectedState = id; selectedEdge = null; syncSelection(); reportSelection(() => callbacks.selectState(id));
  }
  function setSelectedEdge(id: string): void {
    if (!edges.has(id) || destroyed) return;
    selectedState = null; selectedEdge = id; syncSelection(); reportSelection(() => callbacks.selectEdge(id));
  }
  function validEndpoints(from: string, to: string, edgeId?: string): boolean {
    if (!nodes.has(from) || !nodes.has(to)) { announce('起点与终点必须是当前图中的状态。'); return false; }
    if (from === to) { announce('不能将状态连接到自身。'); return false; }
    if (model.draft.edges.some(edge => edge.id !== edgeId && edge.from === from && edge.to === to)) { announce('这两个状态之间已存在同方向连线。'); return false; }
    return true;
  }
  function connect(from: string, to: string): void {
    if (blocked() || !validEndpoints(from, to)) return;
    if (model.draft.edges.length >= 8) { announce('最多支持 8 条连线。'); return; }
    connecting = false; connectSource = null; syncSelection();
    invoke(() => callbacks.connect(from, to), `已选择 ${stateName(from)} → ${stateName(to)}。请在新增连线表单确认标识并提交。`, true);
  }
  function activateState(id: string): void {
    setSelectedState(id);
    if (!connecting || blocked()) return;
    if (!connectSource) { connectSource = id; createFrom.value = id; syncSelection(); announce(`已选起点 ${stateName(id)}，请选择终点。Esc 取消。`); return; }
    createTo.value = id; connect(connectSource, id);
  }
  function commitMove(id: string, point: GraphPoint): void {
    if (blocked() || model.layoutEditable !== true) return;
    const bounded = clampGraphPoint(point);
    if (!model.draft.states.some(state => state.id === id)) return;
    const authored = model.positions && Object.prototype.hasOwnProperty.call(model.positions, id) ? model.positions[id] : undefined;
    // Display-only defaults are not authored positions. Explicitly saving the
    // displayed default must create metadata rather than silently doing nothing.
    if (authored && authored.x === bounded.x && authored.y === bounded.y) return;
    invoke(() => callbacks.moveNode(id, bounded.x, bounded.y), `正在保存 ${stateName(id)} 的位置（${bounded.x}, ${bounded.y}）。`);
  }
  function updateOptions(select: HTMLSelectElement): void {
    const value = select.value;
    select.replaceChildren(...model.draft.states.map(state => { const option = html('option', '', `${state.name} · ${state.id}`); option.value = state.id; return option; }));
    if (nodes.has(value)) select.value = value;
  }
  function syncControls(): void {
    const locked = blocked();
    const tempo = tempoReadonly();
    mode.hidden = tempo; createForm.hidden = tempo;
    if (tempo) { positionForm.hidden = true; retargetForm.hidden = true; }
    section.classList.toggle('is-layout-readonly', model.layoutEditable !== true);
    help.textContent = tempo ? '恒定速度项目：可选择、平移与缩放查看；状态结构与布局只读。' : model.layoutEditable !== true ? '点击选择状态或连线。当前工具不支持保存位置；可继续使用连线及结构编辑表单。' : '点击选择状态或连线。拖动状态可保存布局；聚焦状态后按方向键移动，Shift 加速，Esc 取消。';
    mode.disabled = locked || model.draft.states.length < 2 || model.draft.edges.length >= 8;
    mode.textContent = connecting ? '取消连线' : '连接状态'; mode.setAttribute('aria-pressed', String(connecting));
    section.classList.toggle('is-connecting', connecting); section.setAttribute('aria-busy', String(locked));
    for (const control of [xInput, yInput, move]) control.disabled = locked || model.layoutEditable !== true;
    for (const control of [retargetFrom, retargetTo, retarget]) control.disabled = locked;
    for (const control of [createFrom, createTo, create]) control.disabled = locked || model.draft.edges.length >= 8 || model.draft.states.length < 2;
    syncStructureControls(locked); syncNavigation();
    for (const view of nodes.values()) { view.button.dataset.moveDisabled = String(locked || model.layoutEditable !== true); view.button.setAttribute('aria-description', locked ? '可选择查看；当前不能移动或连接。' : model.layoutEditable !== true ? '可选择查看；当前工具不支持移动位置。' : '可拖动或用方向键移动。'); }
  }
  function syncStructureControls(locked: boolean): void {
    const state = model.draft.states.find(item => item.id === selectedState);
    const edge = model.draft.edges.find(item => item.id === selectedEdge);
    split.hidden = tempoReadonly() || !state || !callbacks.requestSplit; merge.hidden = tempoReadonly() || !state || !callbacks.requestMerge; removeEdge.hidden = tempoReadonly() || !edge || !callbacks.requestRemoveEdge;
    const splitReason = !state ? '' : state.layers.length < 2 ? '拆分需至少两条音轨。' : model.draft.states.length >= 8 || model.draft.edges.length >= 8 ? '状态或连线已达上限，不能拆分。' : '';
    const incoming = state ? model.draft.edges.filter(item => item.to === state.id) : [];
    const predecessor = model.draft.states.find(item => item.id === incoming[0]?.from);
    const mergeReason = !state ? '' : state.id === model.draft.initial_state ? '初始状态不能合并。' : model.draft.states.length <= 2 ? '至少保留两个状态。' : model.draft.edges.some(item => item.from === state.id) || incoming.length !== 1 ? '合并需要恰有一条入边且没有出边。' : !predecessor || predecessor.layers.length + state.layers.length > 4 ? '合并后不能超过四条音轨。' : '';
    const removeReason = edge && model.draft.edges.length <= 1 ? '至少保留一条连线。' : '';
    split.disabled = locked || !state || Boolean(splitReason); merge.disabled = locked || !state || Boolean(mergeReason); removeEdge.disabled = locked || !edge || Boolean(removeReason);
    split.title = splitReason || '前往拆分表单，确认音轨和新状态标识后提交。'; merge.title = mergeReason || '前往合并表单，确认后提交。'; removeEdge.title = removeReason || '前往移除表单，核对图仍可达后提交。';
    const explanations = [!split.hidden ? splitReason : '', !merge.hidden ? mergeReason : '', !removeEdge.hidden ? removeReason : ''].filter(Boolean);
    const visible = !split.hidden || !merge.hidden || !removeEdge.hidden;
    structureActions.hidden = !visible; structureHint.hidden = !visible;
    structureHint.textContent = explanations.length ? explanations.join(' ') : '这些按钮打开对应确认表单；提交后由引擎验证，画布不会提前改变。';
  }
  function syncSelection(): void {
    for (const [id, view] of nodes) {
      view.button.classList.toggle('is-selected', id === selectedState); view.button.classList.toggle('is-connect-source', id === connectSource); view.button.setAttribute('aria-pressed', String(id === selectedState));
    }
    for (const [id, view] of edges) {
      const selected = id === selectedEdge, route = model.draft.route.edge_ids.includes(id);
      view.group.classList.toggle('is-selected', selected); view.group.classList.toggle('is-route', route);
      view.hit.setAttribute('aria-pressed', String(selected)); view.button.setAttribute('aria-pressed', String(selected)); view.button.classList.toggle('is-selected', selected);
      view.line.setAttribute('marker-end', `url(#${uid}-arrow-${selected ? 'selected' : route ? 'route' : 'normal'})`);
    }
    positionForm.hidden = tempoReadonly() || !selectedState; retargetForm.hidden = tempoReadonly() || !selectedEdge;
    const bound = `${identity}\n${selectedState || ''}\n${selectedEdge || ''}`;
    const edge = model.draft.edges.find(item => item.id === selectedEdge), state = model.draft.states.find(item => item.id === selectedState);
    if (state) selection.textContent = `状态：${state.name} · ${state.id} · ${state.layers.length} 条音轨${state.id === model.draft.initial_state ? ' · 初始状态' : ''}`;
    else if (edge) selection.textContent = `连线：${edge.id} · ${stateName(edge.from)} → ${stateName(edge.to)}`;
    else selection.textContent = tempoReadonly() ? '选择状态或连线查看；结构与布局只读。' : '选择状态可定位、拆分或合并；选择连线可重连或移除。';
    if (inspectorBinding !== bound) {
      inspectorBinding = bound;
      if (state) { const point = positions.get(state.id)!; xInput.value = String(point.x); yInput.value = String(point.y); }
      if (edge) { retargetFrom.value = edge.from; retargetTo.value = edge.to; }
    }
    syncControls();
  }
  function draw(): void {
    const bounds = graphContentBounds(positions.values());
    let width = Math.max(960, bounds.left + bounds.width), height = Math.max(410, bounds.top + bounds.height);
    for (const [id, view] of nodes) {
      const point = positions.get(id); if (!point) continue;
      view.button.style.left = `${point.x + GRAPH_CANVAS.padding}px`; view.button.style.top = `${point.y + GRAPH_CANVAS.padding}px`;
      width = Math.max(width, point.x + GRAPH_CANVAS.nodeWidth + GRAPH_CANVAS.padding * 2 + 80);
      height = Math.max(height, point.y + GRAPH_CANVAS.nodeHeight + GRAPH_CANVAS.padding * 2);
    }
    stageSize = { x: width, y: height };
    stage.style.width = `${width}px`; stage.style.height = `${height}px`; applyViewport();
    connections.setAttribute('width', String(width)); connections.setAttribute('height', String(height)); connections.setAttribute('viewBox', `0 0 ${width} ${height}`);
    for (const edge of model.draft.edges) {
      const view = edges.get(edge.id), from = positions.get(edge.from), to = positions.get(edge.to); if (!view || !from || !to) continue;
      const reciprocal = model.draft.edges.some(other => other.id !== edge.id && other.from === edge.to && other.to === edge.from);
      const geometry = graphEdgeGeometry(from, to, reciprocal, edge.from === edge.to);
      view.line.setAttribute('d', geometry.path); view.hit.setAttribute('d', geometry.path);
      view.badge.setAttribute('x', String(geometry.label.x)); view.badge.setAttribute('y', String(geometry.label.y - 10));
    }
  }
  function syncNavigation(): void {
    zoomValue.textContent = `${Math.round(zoom * 100)}%`;
    zoomOut.disabled = destroyed || zoom <= GRAPH_VIEWPORT.minZoom;
    zoomIn.disabled = destroyed || zoom >= GRAPH_VIEWPORT.maxZoom;
    resetView.disabled = destroyed; fitView.disabled = destroyed;
    focusView.disabled = destroyed || !selectedState || !nodes.has(selectedState);
  }
  function applyViewport(): void {
    stage.style.transform = `scale(${zoom})`;
    extent.style.width = `${Math.ceil(stageSize.x * zoom)}px`;
    extent.style.height = `${Math.ceil(stageSize.y * zoom)}px`;
    syncNavigation();
  }
  function setScroll(point: GraphPoint): void {
    viewport.scrollLeft = Math.max(0, point.x); viewport.scrollTop = Math.max(0, point.y);
  }
  function endPan(restore = false): void {
    if (!pan) return;
    const active = pan; pan = null; viewport.classList.remove('is-panning');
    if (viewport.hasPointerCapture?.(active.pointerId)) viewport.releasePointerCapture(active.pointerId);
    if (restore) setScroll(active.scroll);
    else announce('已平移视图。项目位置未修改。');
  }
  function cancelGestures(): void { cancelDrag(); endPan(); }
  function setZoom(next: number, anchor = { x: viewport.clientWidth / 2, y: viewport.clientHeight / 2 }): void {
    if (destroyed) return;
    cancelGestures();
    const bounded = clampGraphZoom(next);
    const scroll = graphZoomScroll({ x: viewport.scrollLeft, y: viewport.scrollTop }, anchor, zoom, bounded);
    zoom = bounded; applyViewport(); setScroll(scroll);
    announce(`画布缩放 ${Math.round(zoom * 100)}%。仅改变视图，项目位置未修改。`);
  }
  function stepZoom(direction: number, anchor?: GraphPoint): void {
    const next = direction > 0 ? ZOOM_STEPS.find(value => value > zoom + .00001) ?? GRAPH_VIEWPORT.maxZoom
      : [...ZOOM_STEPS].reverse().find(value => value < zoom - .00001) ?? GRAPH_VIEWPORT.minZoom;
    setZoom(next, anchor);
  }
  function fitGraph(): void {
    if (destroyed || viewport.clientWidth <= 0 || viewport.clientHeight <= 0) return;
    cancelGestures();
    const fitted = graphFitView(graphContentBounds(positions.values()), { x: viewport.clientWidth, y: viewport.clientHeight });
    zoom = fitted.zoom; applyViewport(); setScroll(fitted.scroll);
    const bounds = graphContentBounds(positions.values());
    announce(bounds.width * zoom > viewport.clientWidth || bounds.height * zoom > viewport.clientHeight
      ? '已缩小至最小比例；窗口过窄，请滚动查看其余状态。项目未修改。'
      : '已显示全部状态。缩放和平移不修改项目。');
  }
  function focusSelection(): void {
    if (destroyed || !selectedState) return;
    cancelGestures();
    const point = positions.get(selectedState); if (!point) return;
    // A far-away state selected at fit-all zoom should be readable immediately.
    zoom = Math.max(zoom, 1); applyViewport();
    setScroll({ x: (point.x + GRAPH_CANVAS.padding + GRAPH_CANVAS.nodeWidth / 2) * zoom - viewport.clientWidth / 2,
      y: (point.y + GRAPH_CANVAS.padding + GRAPH_CANVAS.nodeHeight / 2) * zoom - viewport.clientHeight / 2 });
    nodes.get(selectedState)?.button.focus({ preventScroll: true });
    announce(`已定位 ${stateName(selectedState)}。项目位置未修改。`);
  }
  function cancelDrag(message = '已取消移动，位置未修改。'): void {
    if (!drag) return;
    const active = drag; drag = null;
    active.button.classList.remove('is-dragging');
    if (active.button.hasPointerCapture?.(active.pointerId)) active.button.releasePointerCapture(active.pointerId);
    positions = graphNodePositions(model.draft.states, model.positions); draw(); announce(message);
  }
  function startDrag(event: PointerEvent, id: string, view: NodeView): void {
    if (event.button !== 0 || event.isPrimary === false || blocked() || model.layoutEditable !== true || connecting || drag || pan) return;
    const point = positions.get(id); if (!point) return;
    // Capture selection before the gesture, so related controls follow the canvas.
    view.button.focus({ preventScroll: true }); setSelectedState(id);
    if (blocked() || !nodes.has(id)) return;
    drag = { id, pointerId: event.pointerId, start: { ...point }, point: { ...point }, client: { x: event.clientX, y: event.clientY }, scroll: { x: viewport.scrollLeft, y: viewport.scrollTop }, moved: false, button: view.button, identity, zoom };
    view.button.setPointerCapture(event.pointerId);
  }
  function moveDrag(event: PointerEvent): void {
    if (!drag || drag.pointerId !== event.pointerId || blocked()) return;
    const dx = event.clientX - drag.client.x + viewport.scrollLeft - drag.scroll.x, dy = event.clientY - drag.client.y + viewport.scrollTop - drag.scroll.y;
    if (!drag.moved && Math.hypot(dx, dy) < 4) return;
    drag.moved = true; drag.point = clampGraphPoint({ x: drag.start.x + dx / drag.zoom, y: drag.start.y + dy / drag.zoom });
    positions.set(drag.id, drag.point); drag.button.classList.add('is-dragging'); draw(); event.preventDefault();
  }
  function endDrag(event: PointerEvent): void {
    if (!drag || drag.pointerId !== event.pointerId) return;
    const active = drag; drag = null;
    active.button.classList.remove('is-dragging');
    if (active.button.hasPointerCapture?.(active.pointerId)) active.button.releasePointerCapture(active.pointerId);
    positions = graphNodePositions(model.draft.states, model.positions); draw();
    if (active.moved) { suppressClick = active.id; if (active.identity === identity) commitMove(active.id, active.point); }
  }
  function nodeKey(event: KeyboardEvent, id: string): void {
    if (event.altKey || event.ctrlKey || event.metaKey || blocked() || model.layoutEditable !== true || connecting || drag || event.repeat) return;
    const offsets: Record<string, GraphPoint> = { ArrowLeft: { x: -1, y: 0 }, ArrowRight: { x: 1, y: 0 }, ArrowUp: { x: 0, y: -1 }, ArrowDown: { x: 0, y: 1 } };
    const offset = offsets[event.key], point = positions.get(id); if (!offset || !point) return;
    event.preventDefault(); setSelectedState(id);
    const step = GRAPH_CANVAS.keyStep * (event.shiftKey ? 4 : 1); commitMove(id, { x: point.x + offset.x * step, y: point.y + offset.y * step });
  }
  function buildNode(state: GraphState): NodeView {
    const card = button('', 'graph-canvas-node'); card.dataset.stateId = state.id; card.setAttribute('aria-describedby', help.id);
    const top = html('span', 'graph-canvas-node-top'), name = html('strong'), badge = html('span', 'graph-canvas-initial', '初始');
    top.append(name, badge); const id = html('span', 'graph-canvas-node-id'), tracks = html('span', 'graph-canvas-node-tracks'); card.append(top, id, tracks);
    const view = { button: card, name, id, badge, tracks };
    card.addEventListener('click', () => { if (suppressClick === state.id) { suppressClick = null; return; } suppressClick = null; activateState(state.id); });
    card.addEventListener('pointerdown', event => { suppressClick = null; startDrag(event, state.id, view); });
    card.addEventListener('pointermove', moveDrag); card.addEventListener('pointerup', endDrag);
    card.addEventListener('pointercancel', event => { if (drag?.pointerId === event.pointerId) cancelDrag(); }); card.addEventListener('lostpointercapture', event => { if (drag?.id === state.id && drag.pointerId === event.pointerId) cancelDrag(); });
    card.addEventListener('keydown', event => { if (event.key === 'Enter' || event.key === ' ') suppressClick = null; nodeKey(event, state.id); }); nodeLayer.append(card); return view;
  }
  function buildEdge(edge: GraphEdge): EdgeView {
    const group = svg('g'); group.classList.add('graph-canvas-edge'); group.dataset.edgeId = edge.id;
    const line = svg('path'); line.classList.add('graph-canvas-edge-line'); line.setAttribute('aria-hidden', 'true');
    const hit = svg('path'); hit.classList.add('graph-canvas-edge-hit'); hit.setAttribute('tabindex', '0'); hit.setAttribute('role', 'button');
    const badge = svg('text'); badge.classList.add('graph-canvas-edge-label'); badge.setAttribute('text-anchor', 'middle'); badge.setAttribute('aria-hidden', 'true');
    group.append(line, hit, badge); edgeLayer.append(group);
    hit.addEventListener('click', () => setSelectedEdge(edge.id)); hit.addEventListener('keydown', event => { if (event.key === 'Enter' || event.key === ' ') { event.preventDefault(); setSelectedEdge(edge.id); } });
    const item = button('', 'graph-canvas-edge-option'); item.dataset.edgeId = edge.id; item.addEventListener('click', () => setSelectedEdge(edge.id)); edgeList.append(item);
    return { group, hit, line, badge, button: item };
  }
  function update(next: GraphCanvasModel): void {
    if (destroyed) return;
    const nextIdentity = draftIdentity(next), changed = nextIdentity !== identity;
    if (drag && (changed || next.disabled || next.layoutEditable !== true)) cancelDrag('画布已刷新，未提交进行中的移动。');
    if (pan && changed) endPan(true);
    model = next; identity = nextIdentity;
    if (changed || next.disabled) { connecting = false; connectSource = null; }
    if (next.selectedStateId !== undefined) selectedState = next.selectedStateId;
    if (next.selectedEdgeId !== undefined) selectedEdge = next.selectedEdgeId;
    if (selectedState && !next.draft.states.some(state => state.id === selectedState)) selectedState = null;
    if (selectedEdge && !next.draft.edges.some(edge => edge.id === selectedEdge)) selectedEdge = null;
    if (selectedState && selectedEdge) selectedEdge = null;
    positions = graphNodePositions(next.draft.states, next.positions);
    if (drag) positions.set(drag.id, drag.point);
    for (const [id, view] of nodes) if (!next.draft.states.some(state => state.id === id)) { if (view.button === doc.activeElement) viewport.focus({ preventScroll: true }); view.button.remove(); nodes.delete(id); }
    for (const state of next.draft.states) {
      const view = nodes.get(state.id) || buildNode(state); nodes.set(state.id, view);
      view.name.textContent = state.name; view.id.textContent = state.id; view.badge.hidden = state.id !== next.draft.initial_state;
      view.tracks.textContent = `${state.layers.length} 条音轨 · ${state.layers.map(layer => layer.name || layer.sound_name || layer.id).join(' / ')}`;
      view.button.title = `${state.name}\n${state.id}\n${view.tracks.textContent}`;
      view.button.setAttribute('aria-label', `${state.name}，状态 ${state.id}，${state.layers.length} 条音轨${state.id === next.draft.initial_state ? '，初始状态' : ''}`);
    }
    for (const [id, view] of edges) if (!next.draft.edges.some(edge => edge.id === id)) { if (view.hit === doc.activeElement || view.button === doc.activeElement) viewport.focus({ preventScroll: true }); view.group.remove(); view.button.remove(); edges.delete(id); }
    for (const edge of next.draft.edges) {
      const view = edges.get(edge.id) || buildEdge(edge); edges.set(edge.id, view);
      const route = next.draft.route.edge_ids.includes(edge.id), description = `${edge.id} · ${stateName(edge.from)} → ${stateName(edge.to)}${route ? ' · 默认路线' : ''}`;
      view.hit.setAttribute('aria-label', description); view.badge.textContent = edge.id; view.button.textContent = description;
    }
    const options = JSON.stringify(next.draft.states.map(state => [state.id, state.name]));
    if (lastStateOptions !== options) { lastStateOptions = options; for (const select of [createFrom, createTo, retargetFrom, retargetTo]) updateOptions(select); if (createFrom.value === createTo.value && next.draft.states[1]) createTo.value = next.draft.states[1].id; }
    draw(); syncSelection();
    if (changed && !busy) announce(authoritativeStatus());
  }
  zoomOut.addEventListener('click', () => stepZoom(-1));
  zoomIn.addEventListener('click', () => stepZoom(1));
  resetView.addEventListener('click', () => setZoom(1));
  fitView.addEventListener('click', fitGraph);
  focusView.addEventListener('click', focusSelection);
  viewport.addEventListener('wheel', event => {
    if (destroyed || (!event.ctrlKey && !event.metaKey) || !Number.isFinite(event.deltaY) || event.deltaY === 0) return;
    event.preventDefault();
    const rect = viewport.getBoundingClientRect();
    // Trackpad pinch generates many tiny Ctrl-wheel events. Scale proportionally
    // rather than skipping a full preset per event. Line/page units are normalized.
    const unit = event.deltaMode === 1 ? 16 : event.deltaMode === 2 ? Math.max(1, viewport.clientHeight) : 1;
    const delta = Math.max(-240, Math.min(240, event.deltaY * unit));
    setZoom(zoom * Math.exp(-delta * .002), { x: event.clientX - rect.left - viewport.clientLeft, y: event.clientY - rect.top - viewport.clientTop });
  }, { passive: false });
  viewport.addEventListener('pointerdown', event => {
    if (destroyed || pan || drag || event.isPrimary === false || event.pointerType === 'touch' || (event.button !== 0 && event.button !== 1)) return;
    const target = event.target as Element | null;
    // Do not turn a node or SVG edge selection into background pan.
    if (event.button === 0 && target?.closest('button, input, select, textarea, [role="button"]')) return;
    event.preventDefault(); viewport.focus({ preventScroll: true });
    pan = { pointerId: event.pointerId, client: { x: event.clientX, y: event.clientY }, scroll: { x: viewport.scrollLeft, y: viewport.scrollTop } };
    viewport.setPointerCapture(event.pointerId); viewport.classList.add('is-panning');
  });
  viewport.addEventListener('pointermove', event => {
    if (!pan || event.pointerId !== pan.pointerId || destroyed) return;
    event.preventDefault(); setScroll({ x: pan.scroll.x - event.clientX + pan.client.x, y: pan.scroll.y - event.clientY + pan.client.y });
  });
  viewport.addEventListener('pointerup', event => { if (pan?.pointerId === event.pointerId) endPan(); });
  viewport.addEventListener('pointercancel', event => { if (pan?.pointerId === event.pointerId) endPan(true); });
  viewport.addEventListener('lostpointercapture', event => { if (pan?.pointerId === event.pointerId) endPan(true); });
  viewport.addEventListener('keydown', event => {
    if (destroyed || event.target !== viewport || event.altKey || event.ctrlKey || event.metaKey || event.isComposing || drag || pan) return;
    const directions: Record<string, GraphPoint> = { ArrowLeft: { x: -1, y: 0 }, ArrowRight: { x: 1, y: 0 }, ArrowUp: { x: 0, y: -1 }, ArrowDown: { x: 0, y: 1 } };
    const direction = directions[event.key];
    if (direction) {
      event.preventDefault(); const step = GRAPH_VIEWPORT.panStep * (event.shiftKey ? 4 : 1);
      setScroll({ x: viewport.scrollLeft + direction.x * step, y: viewport.scrollTop + direction.y * step });
      announce('已平移视图。项目位置未修改。');
    } else if (['+', '=', '-', '0', 'f', 'F'].includes(event.key)) {
      event.preventDefault();
      if (event.key === '0') setZoom(1); else if (event.key.toLowerCase() === 'f') fitGraph(); else stepZoom(event.key === '-' ? -1 : 1);
    }
  });
  split.addEventListener('click', () => {
    if (blocked() || split.disabled || !selectedState || !callbacks.requestSplit) return;
    const id = selectedState; reportSelection(() => callbacks.requestSplit!(id)); announce('请在拆分表单确认音轨和新状态标识，再提交。');
  });
  merge.addEventListener('click', () => {
    if (blocked() || merge.disabled || !selectedState || !callbacks.requestMerge) return;
    const id = selectedState; reportSelection(() => callbacks.requestMerge!(id)); announce('请在合并表单核对状态与前驱，再提交。');
  });
  removeEdge.addEventListener('click', () => {
    if (blocked() || removeEdge.disabled || !selectedEdge || !callbacks.requestRemoveEdge) return;
    const id = selectedEdge; reportSelection(() => callbacks.requestRemoveEdge!(id)); announce('请在移除连线表单核对连线，再提交。图仍须从初始状态可达。');
  });
  mode.addEventListener('click', () => {
    if (blocked()) return;
    connecting = !connecting; connectSource = null; syncSelection();
    announce(connecting ? '请选择起点状态，再选择终点。也可用下方起点、终点控件添加连线。Esc 取消。' : '已取消连线。');
  });
  section.addEventListener('keydown', event => {
    if (event.key !== 'Escape') return;
    const target = event.target as HTMLElement | null;
    // Do not steal keyboard behavior from editable/native selection controls.
    if (target?.closest('input, textarea, select, [contenteditable]:not([contenteditable="false"])')) return;
    if (drag) { event.preventDefault(); event.stopPropagation(); suppressClick = drag.id; cancelDrag(); }
    else if (pan) { event.preventDefault(); event.stopPropagation(); endPan(true); announce('已取消平移，视图已恢复。'); }
    else if (connecting) { event.preventDefault(); connecting = false; connectSource = null; syncSelection(); announce('已取消连线。'); }
  });
  positionForm.addEventListener('submit', event => {
    event.preventDefault(); if (blocked() || model.layoutEditable !== true || !selectedState || !positionForm.reportValidity()) return;
    const x = xInput.valueAsNumber, y = yInput.valueAsNumber;
    if (!Number.isInteger(x) || !Number.isInteger(y) || x < 0 || y < 0 || x > GRAPH_CANVAS.maxCoordinate || y > GRAPH_CANVAS.maxCoordinate) { announce('坐标必须是 0–4096 的整数。'); return; }
    commitMove(selectedState, { x, y });
  });
  createForm.addEventListener('submit', event => { event.preventDefault(); connect(createFrom.value, createTo.value); });
  retargetForm.addEventListener('submit', event => {
    event.preventDefault(); if (blocked() || !selectedEdge) return;
    const edge = model.draft.edges.find(item => item.id === selectedEdge); if (!edge) return;
    const from = retargetFrom.value, to = retargetTo.value;
    if (edge.from === from && edge.to === to) { announce('请选择不同于当前值的起点或终点。'); return; }
    if (!validEndpoints(from, to, edge.id)) return;
    invoke(() => callbacks.retarget(edge.id, from, to), `正在重连 ${edge.id}，等待项目确认。`);
  });
  update(initial);
  return { update, destroy(): void { if (destroyed) return; cancelDrag(); endPan(); destroyed = true; section.remove(); nodes.clear(); edges.clear(); } };
}
