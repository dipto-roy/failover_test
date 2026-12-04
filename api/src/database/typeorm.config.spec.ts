import { buildTypeOrmOptions } from './typeorm.config';

const env = {
  host: 'haproxy',
  writePort: 5000,
  readPort: 5001,
  user: 'app',
  password: 'pw',
  database: 'appdb',
  poolMax: 15,
};

describe('buildTypeOrmOptions', () => {
  const opts = buildTypeOrmOptions(env) as any;

  it('routes writes to :5000 and reads to :5001', () => {
    expect(opts.replication.master).toMatchObject({ host: 'haproxy', port: 5000, username: 'app', database: 'appdb' });
    expect(opts.replication.slaves).toHaveLength(1);
    expect(opts.replication.slaves[0]).toMatchObject({ host: 'haproxy', port: 5001, username: 'app' });
  });

  it('never auto-syncs or auto-migrates schema', () => {
    expect(opts.synchronize).toBe(false);
    expect(opts.migrationsRun).toBe(false);
    expect(opts.autoLoadEntities).toBe(true);
  });

  it('applies pool and timeout settings from the spec', () => {
    expect(opts.extra).toMatchObject({
      max: 15,
      connectionTimeoutMillis: 5000,
      idleTimeoutMillis: 30000,
      keepAlive: true,
      query_timeout: 35000,
      application_name: 'api',
    });
  });

  it('never installs extensions as the least-privilege app role', () => {
    expect(opts.installExtensions).toBe(false);
  });

  it('logs pool errors by code only', () => {
    expect(typeof opts.poolErrorHandler).toBe('function');
    expect(() => opts.poolErrorHandler(Object.assign(new Error('secret'), { code: '57P01' }))).not.toThrow();
  });

  it('honours a custom pool size', () => {
    expect((buildTypeOrmOptions({ ...env, poolMax: 7 }) as any).extra.max).toBe(7);
  });

  it('does not mutate its input', () => {
    const frozen = Object.freeze({ ...env });
    expect(() => buildTypeOrmOptions(frozen)).not.toThrow();
  });
});
