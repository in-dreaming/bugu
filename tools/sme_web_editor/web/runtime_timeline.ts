import type { RuntimeTimelineReview, RuntimeTimelineRequest } from '../runtime_timeline_contract.ts';

export type RuntimeTimelineSelection = { kind: 'state' | 'transition'; occurrence: number } | { kind: 'stop' };
export interface RuntimeTimelineEntry { selection: RuntimeTimelineSelection; label: string; frame: number; overlapFrames: number; request: RuntimeTimelineRequest }
export interface RuntimeTimelineViewModel { disabled: boolean; canSeek: boolean }
export interface RuntimeTimelineView {
  update(model: RuntimeTimelineViewModel): void;
  destroy(): void;
}
export function runtimeFrameLabel(frame: number, rate = 48000): string { return `${frame} frames · ${(frame / rate).toFixed(6)} s`; }
/** These are report observations, not reconstructed audible state lifetimes. */
export function runtimeTimelineEntries(report: RuntimeTimelineReview): RuntimeTimelineEntry[] {
  const entries: RuntimeTimelineEntry[] = [];
  for (const occurrence of report.occurrences) {
    const index = occurrence.occurrence;
    if (index > 0) {
      const transition = report.transitions[index - 1];
      entries.push({ selection: { kind: 'transition', occurrence: transition.occurrence }, label: `切换 #${transition.occurrence + 1} · ${transition.edgeId} · 状态出现 #${transition.fromOccurrence + 1} → #${transition.toOccurrence + 1}`, frame: transition.onsetFrame, overlapFrames: transition.overlapFrames, request: report.requests[index] });
    }
    entries.push({ selection: { kind: 'state', occurrence: index }, label: `状态出现 #${index + 1} · ${occurrence.stateId}`, frame: occurrence.entryFrame, overlapFrames: 0, request: report.requests[index] });
  }
  const stop = report.requests[report.requests.length - 1];
  entries.push({ selection: { kind: 'stop' }, label: 'Stop · 生效观察', frame: stop.effectiveFrame, overlapFrames: 0, request: stop });
  return entries;
}
/** Caller supplies identity/receipt authority; every action also rechecks it there. */
export function createRuntimeTimelineView(host: HTMLElement, report: RuntimeTimelineReview, initial: RuntimeTimelineViewModel, callbacks: {
  seek(frame: number, selection: RuntimeTimelineSelection): void;
  focusGraph(selection: RuntimeTimelineSelection): void;
}): RuntimeTimelineView {
  const make = <K extends keyof HTMLElementTagNameMap>(tag: K, text = '', className = ''): HTMLElementTagNameMap[K] => {
    const element = document.createElement(tag); element.textContent = text; element.className = className; return element;
  };
  let model = initial, destroyed = false, selectedIndex: number | null = null;
  const entries = runtimeTimelineEntries(report), buttons: HTMLButtonElement[] = [];
  host.replaceChildren();
  const heading = make('h3', '已保存执行观察 · 按路线出现顺序');
  const summary = make('p', `Build ${report.routeMode === 'custom' ? '临时自定义' : '默认'}路线 · ${report.timing === 'constant-tempo' ? `恒定 ${report.constantTempo!.bpm} BPM` : report.timing === 'exit-cue' ? '出口 Cue' : '普通'} · ${report.occurrences.length} 次状态出现 / ${report.transitions.length} 次切换 · WAV ${runtimeFrameLabel(report.renderedFrames)} · ${report.channels} ch / ${report.sampleRate} Hz`);
  const help = make('p', '每个点是报告中的生效/进入观察；仅切换行绘出实际报告的重叠区间。状态行没有推算的活动时段。Tab 访问按钮，↑/↓ 或 Home/End 选择事件；选择不播放、不加载音频。', 'muted tiny');
  help.id = 'runtime-timeline-keyboard-help';
  const axis = make('div', '', 'runtime-time-axis'); axis.setAttribute('aria-hidden', 'true');
  axis.append(make('span', '0 s'), make('span', `WAV ${(report.renderedFrames / report.sampleRate).toFixed(3)} s`));
  const list = make('ol', '', 'runtime-event-list'); list.setAttribute('aria-label', '执行事件出现顺序'); list.setAttribute('aria-describedby', help.id);
  const details = make('section', '', 'runtime-event-details'); details.setAttribute('aria-labelledby', 'runtime-event-heading');
  const title = make('h3', '选择一个事件查看完整时间记录'); title.id = 'runtime-event-heading';
  const fields = make('dl', '', 'runtime-facts'), facts = make('p', '', 'muted tiny');
  const actions = make('div', '', 'export-actions');
  const seek = make('button', '暂停并定位到此事件（近似）', 'button primary'); seek.type = 'button'; seek.id = 'seek-runtime-event';
  const focus = make('button', '在状态图中选择', 'button'); focus.type = 'button'; focus.id = 'focus-runtime-event';
  const positioning = make('p', '定位使用 HTML 媒体 currentTime，是近似位置，不是采样级精准跳转。先暂停，再限制到已核验 WAV 与浏览器可用时长之内；播放须另行点击播放器。', 'muted tiny');
  actions.append(seek, focus); details.append(title, fields, facts, actions, positioning);
  function appendField(label: string, value: string): void { fields.append(make('dt', label), make('dd', value)); }
  function select(index: number, moveFocus = false): void {
    if (destroyed || model.disabled || !entries[index]) return;
    selectedIndex = index;
    for (const [i, button] of buttons.entries()) { button.setAttribute('aria-pressed', String(i === index)); button.classList.toggle('is-selected', i === index); }
    const entry = entries[index], request = entry.request; title.textContent = entry.label; fields.replaceChildren();
    appendField('脚本请求 / script at', runtimeFrameLabel(request.scriptAtFrame));
    appendField('脚本截止 / deadline', runtimeFrameLabel(request.deadlineFrame));
    appendField('已提交 / submitted', runtimeFrameLabel(request.submittedFrame));
    appendField('接受渲染帧 / accepted render', runtimeFrameLabel(request.acceptedRenderFrame));
    appendField('接受控制 tick / accepted control', String(request.acceptedControlTick));
    appendField('生效 / effective', runtimeFrameLabel(request.effectiveFrame));
    appendField('终态观察 / terminal observed', runtimeFrameLabel(request.terminalObservedFrame));
    appendField('结算观察 / settled', runtimeFrameLabel(request.settledFrame));
    appendField('请求身份', `action ${request.actionId} · ${request.operation} · ${request.requestId} · ${request.terminal}`);
    if (entry.selection.kind === 'state') {
      const occurrence = report.occurrences[entry.selection.occurrence];
      appendField('状态 / 片段', `${occurrence.stateId} / ${occurrence.segmentId} · ${occurrence.trackCount} 轨`);
      appendField('原生状态 / 片段', `${occurrence.nativeStateId} / ${occurrence.nativeSegmentId}`);
      appendField('参考比较窗口（不是可听生命周期）', `${runtimeFrameLabel(occurrence.compareStartFrame)} → ${runtimeFrameLabel(occurrence.compareEndFrame)}`);
      facts.textContent = '状态出现编号保留每一次访问，包括重复状态。进入时间来自请求生效记录，不推算下一次切换前后的可听活动区间。';
    } else if (entry.selection.kind === 'transition') {
      const transition = report.transitions[entry.selection.occurrence];
      appendField('原生边', transition.nativeEdgeId);
      appendField('实际报告切换起点 / onset', runtimeFrameLabel(transition.onsetFrame));
      appendField('重叠长度 / overlap', runtimeFrameLabel(transition.overlapFrames));
      appendField('重叠区间（onset + overlap）', `${transition.onsetFrame} → ${transition.onsetFrame + transition.overlapFrames} frames`);
      appendField('起点 retired groups 计数', String(transition.retiredGroupsAtOnset));
      appendField('settled window 计数', String(transition.settledWindowCount));
      facts.textContent = '切换重叠固定为报告中的 6000 frames（0.125 s）。settled 是一次结算观察，不证明该帧发生了新的 retirement；计数不是推算的音频寿命。';
    } else {
      appendField('WAV 文件长度', runtimeFrameLabel(report.renderedFrames));
      facts.textContent = 'Stop 脚本请求、提交、生效、终态和结算观察各自独立；它们不等于 WAV 文件末尾。';
    }
    update(model);
    if (moveFocus) buttons[index].focus();
  }
  for (const [index, entry] of entries.entries()) {
    const row = make('li', '', `runtime-event runtime-event-${entry.selection.kind}`);
    const button = make('button', `${entry.label} · ${runtimeFrameLabel(entry.frame)}`, 'runtime-event-select'); button.type = 'button'; button.id = `runtime-event-${index}`; button.setAttribute('aria-pressed', 'false');
    button.addEventListener('click', () => select(index));
    button.addEventListener('keydown', event => {
      const next = event.key === 'ArrowDown' || event.key === 'ArrowRight' ? Math.min(entries.length - 1, index + 1) : event.key === 'ArrowUp' || event.key === 'ArrowLeft' ? Math.max(0, index - 1) : event.key === 'Home' ? 0 : event.key === 'End' ? entries.length - 1 : null;
      if (next !== null) { event.preventDefault(); select(next, true); }
    });
    const track = make('div', '', 'runtime-event-track'); track.setAttribute('aria-hidden', 'true');
    const mark = make('span', '', entry.overlapFrames ? 'runtime-event-overlap' : 'runtime-event-point');
    mark.style.setProperty('--event-position', `${100 * entry.frame / report.renderedFrames}%`);
    mark.style.setProperty('--event-width', `${100 * entry.overlapFrames / report.renderedFrames}%`); track.append(mark);
    row.append(button, track); list.append(row); buttons.push(button);
  }
  seek.addEventListener('click', () => { if (!destroyed && !model.disabled && model.canSeek && selectedIndex !== null) callbacks.seek(entries[selectedIndex].frame, entries[selectedIndex].selection); });
  focus.addEventListener('click', () => { if (!destroyed && !model.disabled && selectedIndex !== null && entries[selectedIndex].selection.kind !== 'stop') callbacks.focusGraph(entries[selectedIndex].selection); });
  function update(next: RuntimeTimelineViewModel): void {
    model = next; const unavailable = destroyed || model.disabled;
    for (const button of buttons) button.disabled = unavailable;
    seek.disabled = unavailable || !model.canSeek || selectedIndex === null;
    focus.disabled = unavailable || selectedIndex === null || entries[selectedIndex].selection.kind === 'stop';
    actions.hidden = selectedIndex === null;
    seek.title = model.canSeek ? '只定位已载入并核验的匹配 WAV，不自动播放。' : '请先显式载入匹配 WAV，并等待浏览器读取时长。';
  }
  const cleanup = make('p', `保存的清理观察：worker joined / session closed / provider destroyed；provider ${report.cleanup.providerOpened} opened / ${report.cleanup.providerClosed} closed；shutdown leases ${report.cleanup.shutdownSampleLeases} / instances ${report.cleanup.shutdownLiveInstances}；completion ${report.cleanup.hostCompletionCount} / dropped ${report.cleanup.hostCompletionDropped}。这是原 Build 报告中的记录，不是本次检查重新执行清理。`, 'muted tiny');
  host.append(heading, summary, help, axis, list, details, cleanup); update(model);
  return { update, destroy() { destroyed = true; update(model); host.replaceChildren(); } };
}
