import { BACKOFF_BASE_MS, BACKOFF_CAP_MS, backoffDelay } from './backoff';

describe('backoffDelay', () => {
  it('uses documented constants', () => {
    expect(BACKOFF_BASE_MS).toBe(200);
    expect(BACKOFF_CAP_MS).toBe(3200);
  });

  it('is bounded by base * 2^(attempt-1) with full jitter', () => {
    expect(backoffDelay(1, () => 0.999999)).toBeLessThan(200);
    expect(backoffDelay(2, () => 0.999999)).toBeLessThan(400);
    expect(backoffDelay(3, () => 0.999999)).toBeLessThan(800);
    expect(backoffDelay(4, () => 0.999999)).toBeLessThan(1600);
    expect(backoffDelay(5, () => 0.999999)).toBeLessThan(3200);
  });

  it('caps at 3.2 s for any large attempt', () => {
    expect(backoffDelay(6, () => 0.999999)).toBeLessThan(3200);
    expect(backoffDelay(50, () => 0.999999)).toBeLessThan(3200);
    expect(backoffDelay(10_000, () => 0.999999)).toBeLessThan(3200);
  });

  it('can return 0 and is never negative', () => {
    expect(backoffDelay(3, () => 0)).toBe(0);
    for (let i = 0; i < 200; i++) expect(backoffDelay(4)).toBeGreaterThanOrEqual(0);
  });

  it('returns whole milliseconds', () => {
    expect(Number.isInteger(backoffDelay(3, () => 0.333))).toBe(true);
  });

  it('treats attempt < 1 as attempt 1', () => {
    expect(backoffDelay(0, () => 0.999999)).toBeLessThan(200);
    expect(backoffDelay(-5, () => 0.999999)).toBeLessThan(200);
  });
});
