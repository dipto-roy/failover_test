import { HealthIndicatorService } from '@nestjs/terminus';
import { EntityManager } from 'typeorm';
import { DbRouter } from '../database/db-router.service';
import { PrimaryDbIndicator } from './primary-db.indicator';

const indicatorService = {
  check: (key: string) => ({
    up: () => ({ [key]: { status: 'up' } }),
    down: (data: unknown) => ({ [key]: { status: 'down', ...(data as object) } }),
  }),
} as unknown as HealthIndicatorService;

function build(query: jest.Mock, timeoutMs = 50) {
  const router = {
    withPrimary: jest.fn(async (fn: (em: EntityManager) => Promise<unknown>) => fn({ query } as unknown as EntityManager)),
  } as unknown as DbRouter;
  return new PrimaryDbIndicator(router, indicatorService, timeoutMs);
}

describe('PrimaryDbIndicator', () => {
  it('is up when SELECT 1 succeeds on the primary', async () => {
    const query = jest.fn().mockResolvedValue([{ '?column?': 1 }]);
    await expect(build(query).isHealthy('database')).resolves.toEqual({ database: { status: 'up' } });
    expect(query).toHaveBeenCalledWith('SELECT 1');
  });

  it('is down when the query fails, without leaking the raw error', async () => {
    const query = jest.fn().mockRejectedValue(new Error('password=hunter2 refused'));
    const result = (await build(query).isHealthy('database')) as any;
    expect(result.database.status).toBe('down');
    expect(JSON.stringify(result)).not.toContain('hunter2');
  });

  it('is down when the primary does not answer within the timeout', async () => {
    const query = jest.fn(() => new Promise(() => undefined));
    const result = (await build(query, 20).isHealthy('database')) as any;
    expect(result.database).toMatchObject({ status: 'down', message: 'timeout' });
  });
});
