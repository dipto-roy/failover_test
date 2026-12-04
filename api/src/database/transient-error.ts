const TRANSIENT_SQLSTATES: ReadonlySet<string> = new Set(['57P01', '57P02', '57P03', '25006', '40001', '40P01']);
const TRANSIENT_NODE_CODES: ReadonlySet<string> = new Set(['ECONNRESET', 'ECONNREFUSED', 'EPIPE', 'ETIMEDOUT']);
const TRANSIENT_MESSAGES: readonly RegExp[] = [
  /^Connection terminated/i,
  /timeout exceeded when trying to connect/i,
];
const CONNECTION_EXCEPTION_CLASS = '08';
const MAX_CAUSE_DEPTH = 8;

/** Yields the error and every nested driverError/cause, guarding against cycles. */
function* errorChain(err: unknown): Generator<Record<string, unknown>> {
  const seen = new Set<unknown>();
  let current: unknown = err;
  for (let depth = 0; depth < MAX_CAUSE_DEPTH; depth++) {
    if (typeof current !== 'object' || current === null || seen.has(current)) return;
    seen.add(current);
    const record = current as Record<string, unknown>;
    yield record;
    current = record.driverError ?? record.cause;
  }
}

function codeOf(record: Record<string, unknown>): string | undefined {
  return typeof record.code === 'string' ? record.code : undefined;
}

function isTransientCode(code: string): boolean {
  return (
    TRANSIENT_SQLSTATES.has(code) ||
    TRANSIENT_NODE_CODES.has(code) ||
    code.startsWith(CONNECTION_EXCEPTION_CLASS)
  );
}

function isTransientMessage(record: Record<string, unknown>): boolean {
  const message = record.message;
  return typeof message === 'string' && TRANSIENT_MESSAGES.some((re) => re.test(message));
}

/** True when retrying the whole unit of work may succeed (failover, restart, deadlock, serialization). */
export function isTransient(err: unknown): boolean {
  for (const record of errorChain(err)) {
    const code = codeOf(record);
    if (code !== undefined && isTransientCode(code)) return true;
    if (isTransientMessage(record)) return true;
  }
  return false;
}

/** Stable, low-cardinality label for metrics and logs. */
export function errorCode(err: unknown): string {
  for (const record of errorChain(err)) {
    const code = codeOf(record);
    if (code !== undefined) return code;
  }
  for (const record of errorChain(err)) {
    if (isTransientMessage(record)) return 'connection';
  }
  return 'unknown';
}
