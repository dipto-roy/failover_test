import { buildMigrationOptions, readMigrationEnv } from './migration-config';

const raw = {
  DB_HOST: 'haproxy',
  DB_DIRECT_PORT: '5002',
  DB_NAME: 'appdb',
  DB_MIGRATOR_USER: 'migrator',
  DB_MIGRATOR_PASSWORD: 'pw',
};

describe('readMigrationEnv', () => {
  it('reads the direct (:5002) endpoint and migrator credentials', () => {
    expect(readMigrationEnv(raw)).toEqual({
      host: 'haproxy',
      port: 5002,
      database: 'appdb',
      user: 'migrator',
      password: 'pw',
    });
  });

  it('defaults the port to 5002', () => {
    const { DB_DIRECT_PORT: _drop, ...rest } = raw;
    expect(readMigrationEnv(rest).port).toBe(5002);
  });

  it.each(['DB_HOST', 'DB_NAME', 'DB_MIGRATOR_USER', 'DB_MIGRATOR_PASSWORD'])('fails fast without %s', (key) => {
    const copy: Record<string, string> = { ...raw };
    delete copy[key];
    expect(() => readMigrationEnv(copy)).toThrow(key);
  });
});

describe('buildMigrationOptions', () => {
  const opts = buildMigrationOptions({ host: 'h', port: 5002, database: 'd', user: 'migrator', password: 'p' });

  it('connects directly as migrator without replication', () => {
    expect(opts).toMatchObject({ type: 'postgres', host: 'h', port: 5002, username: 'migrator', database: 'd' });
    expect((opts as any).replication).toBeUndefined();
  });

  it('never synchronizes and includes the migrations', () => {
    expect(opts.synchronize).toBe(false);
    expect((opts.migrations as unknown[]).length).toBeGreaterThan(0);
  });
});
