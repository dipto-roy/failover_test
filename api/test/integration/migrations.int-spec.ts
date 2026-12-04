import { StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import { DataSource } from 'typeorm';
import { buildMigrationOptions } from '../../src/database/migration-config';
import { startPostgres } from '../support/postgres';

describe('migrations (real PostgreSQL 17)', () => {
  let pg: StartedPostgreSqlContainer;
  let ds: DataSource;

  beforeAll(async () => {
    pg = await startPostgres();
    ds = new DataSource(
      buildMigrationOptions({
        host: pg.getHost(),
        port: pg.getPort(),
        database: pg.getDatabase(),
        user: pg.getUsername(),
        password: pg.getPassword(),
      }),
    );
    await ds.initialize();
  });

  afterAll(async () => {
    await ds?.destroy();
    await pg?.stop();
  });

  it('applies cleanly on an empty database', async () => {
    const applied = await ds.runMigrations();
    expect(applied.map((m) => m.name)).toEqual(['CreateOrders1733270400000']);
    const [{ exists }] = await ds.query(`SELECT to_regclass('public.orders') IS NOT NULL AS exists`);
    expect(exists).toBe(true);
  });

  it('is idempotent when re-run', async () => {
    expect(await ds.runMigrations()).toHaveLength(0);
  });

  it('creates the unique idempotency constraint and a positive-amount check', async () => {
    const constraints: { conname: string; contype: string }[] = await ds.query(
      `SELECT conname, contype FROM pg_constraint WHERE conrelid = 'orders'::regclass`,
    );
    expect(constraints).toEqual(
      expect.arrayContaining([expect.objectContaining({ conname: 'orders_idempotency_key_key', contype: 'u' })]),
    );
    await expect(
      ds.query(`INSERT INTO orders (idempotency_key, customer_id, amount_cents) VALUES ('k-neg-0001','c',0)`),
    ).rejects.toMatchObject({ driverError: { code: '23514' } });
  });

  it('reverts cleanly', async () => {
    await ds.undoLastMigration();
    const [{ exists }] = await ds.query(`SELECT to_regclass('public.orders') IS NOT NULL AS exists`);
    expect(exists).toBe(false);
    await ds.runMigrations();
  });
});
