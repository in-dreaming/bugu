/** A request ID is idempotent only within the process that admitted it. */
export function canResubmitPending(pending: { serverInstanceId?: unknown }, currentInstanceId: string | null): boolean {
  return typeof currentInstanceId === 'string' && currentInstanceId.length > 0 &&
    typeof pending.serverInstanceId === 'string' && pending.serverInstanceId === currentInstanceId;
}
