import { validateEnv } from './env.validation';

const valid = {
  DB_HOST: '127.0.0.1',
  DB_USER: 'app',
  DB_PASSWORD: 'secret',
  DB_NAME: 'appdb',
};

describe('validateEnv', () => {
  it('applies defaults and coerces numbers', () => {
    const env = validateEnv({ ...valid, DB_WRITE_PORT: '5000' });
    expect(env.PORT).toBe(3000);
    expect(env.DB_WRITE_PORT).toBe(5000);
    expect(env.DB_READ_PORT).toBe(5001);
    expect(env.DB_DIRECT_PORT).toBe(5002);
    expect(env.DB_POOL_MAX).toBe(15);
    expect(env.TX_BUDGET_MS).toBe(30000);
  });

  it.each(['DB_HOST', 'DB_USER', 'DB_PASSWORD', 'DB_NAME'])('fails fast when %s is missing', (key) => {
    const raw: Record<string, string> = { ...valid };
    delete raw[key];
    expect(() => validateEnv(raw)).toThrow(key);
  });

  it('reports every problem at once', () => {
    expect(() => validateEnv({})).toThrow(/DB_HOST[\s\S]*DB_USER|DB_USER[\s\S]*DB_HOST/);
  });

  it('rejects invalid ports and pool sizes', () => {
    expect(() => validateEnv({ ...valid, DB_WRITE_PORT: '70000' })).toThrow('DB_WRITE_PORT');
    expect(() => validateEnv({ ...valid, DB_POOL_MAX: '0' })).toThrow('DB_POOL_MAX');
  });

  it('ignores unrelated environment variables', () => {
    expect(() => validateEnv({ ...valid, PATH: '/usr/bin', HOME: '/root' })).not.toThrow();
  });

  it('does not leak the password in error messages', () => {
    try {
      validateEnv({ ...valid, DB_PASSWORD: 'hunter2hunter2', DB_WRITE_PORT: 'nope' });
      fail('should throw');
    } catch (e) {
      expect((e as Error).message).not.toContain('hunter2hunter2');
    }
  });
});
