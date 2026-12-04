import { TimeoutError, withTimeout } from './with-timeout';

describe('withTimeout', () => {
  it('resolves with the value when fast enough', async () => {
    await expect(withTimeout(Promise.resolve(7), 100)).resolves.toBe(7);
  });

  it('rejects with TimeoutError when too slow', async () => {
    const slow = new Promise((resolve) => setTimeout(resolve, 200));
    await expect(withTimeout(slow, 10)).rejects.toBeInstanceOf(TimeoutError);
  });

  it('propagates the original rejection', async () => {
    await expect(withTimeout(Promise.reject(new Error('db down')), 100)).rejects.toThrow('db down');
  });

  it('does not keep the event loop alive after settling', async () => {
    jest.useFakeTimers();
    const p = withTimeout(Promise.resolve(1), 10_000);
    await p;
    expect(jest.getTimerCount()).toBe(0);
    jest.useRealTimers();
  });
});
