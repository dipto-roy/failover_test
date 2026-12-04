import { DataSource, QueryRunner } from 'typeorm';
import { DbRouter } from './db-router.service';

function makeRouter() {
  const release = jest.fn().mockResolvedValue(undefined);
  const manager = { tag: 'manager' };
  const createQueryRunner = jest.fn((mode: string) => ({ mode, release, manager }) as unknown as QueryRunner);
  const router = new DbRouter({ createQueryRunner } as unknown as DataSource);
  return { router, createQueryRunner, release, manager };
}

describe('DbRouter', () => {
  it('primary() creates a master query runner', () => {
    const { router, createQueryRunner } = makeRouter();
    router.primary();
    expect(createQueryRunner).toHaveBeenCalledWith('master');
  });

  it('replica() creates a slave query runner', () => {
    const { router, createQueryRunner } = makeRouter();
    router.replica();
    expect(createQueryRunner).toHaveBeenCalledWith('slave');
  });

  it('withPrimary hands out the manager and always releases', async () => {
    const { router, release, manager } = makeRouter();
    await expect(router.withPrimary(async (m) => (m === (manager as any) ? 'ok' : 'bad'))).resolves.toBe('ok');
    expect(release).toHaveBeenCalledTimes(1);
  });

  it('withReplica releases even when the callback throws', async () => {
    const { router, release, createQueryRunner } = makeRouter();
    await expect(router.withReplica(async () => Promise.reject(new Error('boom')))).rejects.toThrow('boom');
    expect(createQueryRunner).toHaveBeenCalledWith('slave');
    expect(release).toHaveBeenCalledTimes(1);
  });
});
