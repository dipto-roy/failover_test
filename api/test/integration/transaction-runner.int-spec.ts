import { StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import { DataSource } from 'typeorm';
import { buildTypeOrmOptions } from '../../src/database/typeorm.config';
import { DbRouter } from '../../src/database/db-router.service';
import { TransactionRunner } from '../../src/database/transaction-runner.service';
import { MetricsService } from '../../src/metrics/metrics.service';
import { Order } from '../../src/orders/order.entity';
import { OrdersService } from '../../src/orders/orders.service';
import { migrate, startPostgres } from '../support/postgres';

describe('TransactionRunner + OrdersService (real PostgreSQL 17)', () => {
  let pg: StartedPostgreSqlContainer;
  let ds: DataSource;
  let metrics: MetricsService;
  let runner: TransactionRunner;
  let orders: OrdersService;

  beforeAll(async () => {
    pg = await startPostgres();
    await migrate(pg);
    const common = { host: pg.getHost(), user: pg.getUsername(), password: pg.getPassword(), database: pg.getDatabase() };
    const opts = buildTypeOrmOptions({ ...common, writePort: pg.getPort(), readPort: pg.getPort(), poolMax: 5 });
    ds = new DataSource({ ...(opts as object), entities: [Order] } as never);
    await ds.initialize();
    metrics = new MetricsService();
    runner = new TransactionRunner(ds, metrics, { sleep: async () => undefined });
    orders = new OrdersService(runner, new DbRouter(ds));
  });

  afterAll(async () => {
    await ds?.destroy();
    await pg?.stop();
  });

  const countByKey = async (key: string): Promise<number> =>
    Number((await ds.query('SELECT count(*)::int AS n FROM orders WHERE idempotency_key = $1', [key]))[0].n);

  it('retries the whole unit when its own backend is terminated mid-transaction', async () => {
    let attempts = 0;
    const result = await runner.run(async (em) => {
      attempts += 1;
      if (attempts === 1) {
        // Simulates failover: the server kills the connection under the transaction (57P01).
        await em.query('SELECT pg_terminate_backend(pg_backend_pid())');
      }
      const [{ ok }] = await em.query('SELECT 42 AS ok');
      return ok;
    });
    expect(result).toBe(42);
    expect(attempts).toBe(2);
    expect(await metrics.render()).toMatch(/db_tx_retries_total\{code="[^"]+"\} 1/);
  });

  it('rolls back the first attempt: no partial writes survive a retry', async () => {
    let attempts = 0;
    await runner.run(async (em) => {
      attempts += 1;
      await em.query(`INSERT INTO orders (idempotency_key, customer_id, amount_cents) VALUES ('rollback-0001','c',1)`);
      if (attempts === 1) await em.query('SELECT pg_terminate_backend(pg_backend_pid())');
    });
    expect(attempts).toBe(2);
    expect(await countByKey('rollback-0001')).toBe(1);
  });

  it('does not retry permanent errors', async () => {
    let attempts = 0;
    await expect(
      runner.run(async (em) => {
        attempts += 1;
        await em.query('SELECT * FROM table_that_does_not_exist');
      }),
    ).rejects.toMatchObject({ driverError: { code: '42P01' } });
    expect(attempts).toBe(1);
  });

  it('create is idempotent: duplicate retry returns the same order and one row', async () => {
    const input = { idempotencyKey: 'dup-key-0001', customerId: 'cust-9', amountCents: 2500 };
    const first = await orders.create(input);
    const second = await orders.create(input);
    expect(first.created).toBe(true);
    expect(second.created).toBe(false);
    expect(second.order.id).toBe(first.order.id);
    expect(await countByKey('dup-key-0001')).toBe(1);
  });

  it('survives an ambiguous commit: connection dies after INSERT, retry finds the row or inserts once', async () => {
    const input = { idempotencyKey: 'ambig-key-0001', customerId: 'cust-9', amountCents: 100 };
    let attempts = 0;
    const result = await runner.run(async (em) => {
      attempts += 1;
      const inserted = await em.query(
        `INSERT INTO orders (idempotency_key, customer_id, amount_cents) VALUES ($1,$2,$3)
         ON CONFLICT (idempotency_key) DO NOTHING RETURNING id`,
        [input.idempotencyKey, input.customerId, input.amountCents],
      );
      if (attempts === 1) await em.query('SELECT pg_terminate_backend(pg_backend_pid())');
      return inserted.length;
    });
    expect(attempts).toBe(2);
    expect(result).toBe(1);
    expect(await countByKey(input.idempotencyKey)).toBe(1);
  });

  it('concurrent creates with one key yield exactly one row', async () => {
    const input = { idempotencyKey: 'race-key-0001', customerId: 'cust-9', amountCents: 7 };
    const results = await Promise.all(Array.from({ length: 8 }, () => orders.create(input)));
    expect(results.filter((r) => r.created)).toHaveLength(1);
    expect(new Set(results.map((r) => r.order.id)).size).toBe(1);
    expect(await countByKey('race-key-0001')).toBe(1);
  });

  it('reuse of a key with another payload is rejected and leaves the original untouched', async () => {
    await orders.create({ idempotencyKey: 'conflict-key-1', customerId: 'a', amountCents: 10 });
    await expect(orders.create({ idempotencyKey: 'conflict-key-1', customerId: 'a', amountCents: 11 })).rejects.toThrow(
      /different payload/,
    );
    const [{ amount_cents }] = await ds.query(`SELECT amount_cents FROM orders WHERE idempotency_key='conflict-key-1'`);
    expect(amount_cents).toBe(10);
  });

  it('reads through primary and replica routes', async () => {
    const { order } = await orders.create({ idempotencyKey: 'read-key-0001', customerId: 'r', amountCents: 5 });
    expect(await orders.findById(order.id, 'strong')).toMatchObject({ id: order.id, amountCents: 5 });
    expect(await orders.findById(order.id)).toMatchObject({ id: order.id });
    expect((await orders.list({ limit: 3, offset: 0 }, 'strong')).length).toBeGreaterThan(0);
  });
});
