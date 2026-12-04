import { errorCode, isTransient } from './transient-error';

const pgError = (code: string, message = 'boom') => Object.assign(new Error(message), { code });
const wrapped = (inner: unknown) => Object.assign(new Error('QueryFailedError'), { driverError: inner });

describe('isTransient', () => {
  it.each(['57P01', '57P02', '57P03', '25006', '40001', '40P01'])('retries SQLSTATE %s', (code) => {
    expect(isTransient(pgError(code))).toBe(true);
  });

  it.each(['08000', '08003', '08006', '08001', '08004', '08P01'])('retries connection-class SQLSTATE %s', (code) => {
    expect(isTransient(pgError(code))).toBe(true);
  });

  it.each(['ECONNRESET', 'ECONNREFUSED', 'EPIPE', 'ETIMEDOUT'])('retries Node error %s', (code) => {
    expect(isTransient(pgError(code))).toBe(true);
  });

  it.each([
    'Connection terminated unexpectedly',
    'Connection terminated due to connection timeout',
    'timeout exceeded when trying to connect',
  ])('retries message "%s"', (message) => {
    expect(isTransient(new Error(message))).toBe(true);
  });

  it.each(['23505', '23503', '42P01', '42601', '22P02', '57014', '28P01'])(
    'does not retry permanent SQLSTATE %s',
    (code) => {
      expect(isTransient(pgError(code))).toBe(false);
    },
  );

  it('does not retry plain errors, strings, null or undefined', () => {
    expect(isTransient(new Error('validation failed'))).toBe(false);
    expect(isTransient('ECONNRESET')).toBe(false);
    expect(isTransient(null)).toBe(false);
    expect(isTransient(undefined)).toBe(false);
  });

  it('unwraps TypeORM driverError', () => {
    expect(isTransient(wrapped(pgError('57P01')))).toBe(true);
    expect(isTransient(wrapped(pgError('23505')))).toBe(false);
  });

  it('unwraps nested cause', () => {
    expect(isTransient(Object.assign(new Error('outer'), { cause: pgError('ECONNRESET') }))).toBe(true);
  });

  it('survives cyclic cause chains', () => {
    const a: Error & { cause?: unknown } = new Error('a');
    const b: Error & { cause?: unknown } = new Error('b');
    a.cause = b;
    b.cause = a;
    expect(isTransient(a)).toBe(false);
  });
});

describe('errorCode', () => {
  it('returns the SQLSTATE or Node code', () => {
    expect(errorCode(pgError('57P01'))).toBe('57P01');
    expect(errorCode(wrapped(pgError('ECONNRESET')))).toBe('ECONNRESET');
  });

  it('labels message-only transient errors as "connection"', () => {
    expect(errorCode(new Error('Connection terminated unexpectedly'))).toBe('connection');
  });

  it('falls back to "unknown"', () => {
    expect(errorCode(new Error('x'))).toBe('unknown');
    expect(errorCode(undefined)).toBe('unknown');
  });
});
