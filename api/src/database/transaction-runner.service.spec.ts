import { DataSource, EntityManager } from 'typeorm';
import { MetricsService } from '../metrics/metrics.service';
import { ConflictException } from '@nestjs/common';
import { DEFAULT_TX_BUDGET_MS, TransactionRunner, TransactionRunnerOptions } from './transaction-runner.service';

const pgError = (code: string) => Object.assign(new Error(`pg ${code}`), { code });

function makeRunner(overrides: Partial<TransactionRunnerOptions> = {}) {
  const em = { tag: 'em' } as unknown as EntityManager;
  const transaction = jest.fn(async (work: (m: EntityManager) => Promise<unknown>) => work(em));
  const dataSource = { transaction } as unknown as DataSource;
  const metrics = new MetricsService();
  const sleeps: number[] = [];
  let clock = 0;
  const options: TransactionRunnerOptions = {
    budgetMs: 30_000,
    now: () => clock,
    sleep: async (ms) => {
      sleeps.push(ms);
      clock += ms;
    },
    random: () => 0.5,
    ...overrides,
  };
  const runner = new TransactionRunner(dataSource, metrics, options);
  return { runner, transaction, metrics, sleeps, em, advance: (ms: number) => (clock += ms) };
}

describe('TransactionRunner', () => {
  it('returns the work result and passes the entity manager', async () => {
    const { runner, em } = makeRunner();
    const work = jest.fn(async (m: EntityManager) => (m === em ? 'ok' : 'wrong'));
    await expect(runner.run(work)).resolves.toBe('ok');
    expect(work).toHaveBeenCalledTimes(1);
  });

  it('retries the whole unit of work on a transient error', async () => {
    const { runner, sleeps, metrics } = makeRunner();
    const work = jest.fn().mockRejectedValueOnce(pgError('57P01')).mockRejectedValueOnce(pgError('ECONNRESET')).mockResolvedValue('done');
    await expect(runner.run(work)).resolves.toBe('done');
    expect(work).toHaveBeenCalledTimes(3);
    expect(sleeps).toHaveLength(2);
    const text = await metrics.render();
    expect(text).toContain('db_tx_retries_total{code="57P01"} 1');
    expect(text).toContain('db_tx_retries_total{code="ECONNRESET"} 1');
    expect(text).toContain('db_tx_failures_total 0');
  });

  it('uses jittered exponential backoff between attempts', async () => {
    const { runner, sleeps } = makeRunner({ random: () => 0.5 });
    const work = jest
      .fn()
      .mockRejectedValueOnce(pgError('57P01'))
      .mockRejectedValueOnce(pgError('57P01'))
      .mockRejectedValueOnce(pgError('57P01'))
      .mockResolvedValue('ok');
    await runner.run(work);
    expect(sleeps).toEqual([100, 200, 400]);
  });

  it('does not retry permanent errors and counts a failure', async () => {
    const { runner, metrics, sleeps } = makeRunner();
    const err = pgError('23503');
    const work = jest.fn().mockRejectedValue(err);
    await expect(runner.run(work)).rejects.toBe(err);
    expect(work).toHaveBeenCalledTimes(1);
    expect(sleeps).toHaveLength(0);
    expect(await metrics.render()).toContain('db_tx_failures_total 1');
  });

  it('stops retrying once the time budget is spent and rethrows the last error', async () => {
    const { runner, metrics, advance, sleeps } = makeRunner({ budgetMs: 5_000, random: () => 0.999999 });
    const last = pgError('57P03');
    const work = jest.fn(async () => {
      advance(2_000); // each attempt burns 2 s
      throw last;
    });
    await expect(runner.run(work)).rejects.toBe(last);
    // t=2000 +199 <5000 retry; t=4598 +799 >=5000 stop => exactly 3 attempts, 2 sleeps
    expect(work).toHaveBeenCalledTimes(3);
    expect(sleeps).toEqual([199, 399]);
    expect(await metrics.render()).toContain('db_tx_failures_total 1');
  });

  it('does not count business exceptions (HttpException) as database failures', async () => {
    const { runner, metrics } = makeRunner();
    const conflict = new ConflictException('dup');
    await expect(runner.run(async () => Promise.reject(conflict))).rejects.toBe(conflict);
    expect(await metrics.render()).toContain('db_tx_failures_total 0');
  });

  it('bounds a hung attempt by the remaining budget', async () => {
    const { runner } = makeRunner({ budgetMs: 1_000 });
    const hung = () => new Promise<never>(() => undefined);
    await expect(runner.run(hung)).rejects.toThrow(/timed out after 1000 ms/);
  });

  it('honours a per-call budget override', async () => {
    const { runner } = makeRunner({ budgetMs: 30_000 });
    const work = jest.fn().mockRejectedValue(pgError('57P01'));
    await expect(runner.run(work, { budgetMs: 0 })).rejects.toThrow('pg 57P01');
    expect(work).toHaveBeenCalledTimes(1);
  });

  it('observes duration for successful and failed runs', async () => {
    const { runner, metrics } = makeRunner();
    await runner.run(async () => 1);
    await expect(runner.run(async () => Promise.reject(pgError('23505')))).rejects.toBeDefined();
    expect(await metrics.render()).toContain('db_tx_duration_seconds_count 2');
  });

  it('defaults to a 30 s budget and real timers when no options are given', async () => {
    expect(DEFAULT_TX_BUDGET_MS).toBe(30_000);
    const dataSource = { transaction: jest.fn(async (w: any) => w({})) } as unknown as DataSource;
    const real = new TransactionRunner(dataSource, new MetricsService());
    await expect(real.run(async () => 42)).resolves.toBe(42);
  });
});
