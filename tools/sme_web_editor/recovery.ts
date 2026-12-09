/** Read-only recovery projection of this live server's retained state.
 * Never interprets disk receipts, clears custody, or retries a publication.
 */
import type { OperationSnapshot, RecoverySnapshot, SessionSnapshot } from './contracts.ts';
export function recoverySnapshot(sessions: Iterable<SessionSnapshot>, operations: Iterable<OperationSnapshot>, instanceId: string): RecoverySnapshot {
  const retained = [...sessions].map(s => ({ id: s.id, projectName: s.projectName, revision: s.revision, dirty: s.draft.dirty, locked: s.locked }));
  const warnings: RecoverySnapshot['warnings'] = [];
  let active: RecoverySnapshot['active'] = null;
  for (const op of operations) {
    if (op.status === 'running') {
      active = { id: op.id, kind: op.kind, phase: op.phase };
      continue; // Finalizing receipts are not terminal evidence.
    }
    const reasons: RecoverySnapshot['warnings'][number]['reasons'] = [];
    if (op.phase === 'custody-unknown') reasons.push('custody_unknown');
    if (op.receiptStatus !== 'persisted') reasons.push('receipt_unconfirmed');
    if (op.publication?.status === 'unknown') reasons.push('publication_unknown');
    else if (op.publication?.status === 'observed' && op.status !== 'succeeded') reasons.push('publication_retained');
    const stage=op.publication?.staging;
    if(stage&&(stage.status==='unknown'||op.status!=='succeeded'))warnings.push({operationId:op.id,kind:op.kind,reasons:[stage.status==='unknown'?'publication_unknown':'publication_retained'],outputRelativePath:stage.outputRelativePath,receiptRelativePath:stage.status==='unknown'?stage.intentRelativePath:stage.receiptRelativePath});
    if (reasons.length) warnings.push({ operationId: op.id, kind: op.kind, reasons,
      ...(op.publication ? { outputRelativePath: op.publication.outputRelativePath, receiptRelativePath: op.publication.receiptRelativePath } : {}) });
  }
  return { scope: 'current-server', instanceId, sessions: retained, warnings, active };
}
