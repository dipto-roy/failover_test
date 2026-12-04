export const BACKOFF_BASE_MS = 200;
export const BACKOFF_CAP_MS = 3200;

/**
 * Exponential backoff with full jitter: uniform in [0, min(cap, base * 2^(attempt-1))).
 * `attempt` is 1-based; `random` is injectable for deterministic tests.
 */
export function backoffDelay(attempt: number, random: () => number = Math.random): number {
  const exponent = Math.max(attempt, 1) - 1;
  const ceiling = Math.min(BACKOFF_CAP_MS, BACKOFF_BASE_MS * 2 ** Math.min(exponent, 30));
  return Math.floor(random() * ceiling);
}
