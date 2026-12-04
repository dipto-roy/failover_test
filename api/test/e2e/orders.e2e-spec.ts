import { INestApplication } from '@nestjs/common';
import { StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import request from 'supertest';
import { bootApp } from '../support/boot-app';
import { migrate, startPostgres } from '../support/postgres';

describe('orders API (e2e, real PostgreSQL 17)', () => {
  let pg: StartedPostgreSqlContainer;
  let app: INestApplication;
  const saved = { ...process.env };
  const body = (over: Record<string, unknown> = {}) => ({
    idempotencyKey: `e2e-${Math.random().toString(36).slice(2, 12)}`,
    customerId: 'cust-1',
    amountCents: 1999,
    ...over,
  });

  beforeAll(async () => {
    pg = await startPostgres();
    await migrate(pg);
    app = await bootApp(pg);
  });

  afterAll(async () => {
    await app?.close();
    await pg?.stop();
    process.env = saved;
  });

  describe('POST /orders', () => {
    it('creates an order (201)', async () => {
      const res = await request(app.getHttpServer()).post('/orders').send(body()).expect(201);
      expect(res.body).toMatchObject({ customerId: 'cust-1', amountCents: 1999, status: 'created' });
      expect(res.body.id).toMatch(/^[0-9a-f-]{36}$/);
    });

    it('replays an identical request idempotently (200, same id)', async () => {
      const payload = body();
      const first = await request(app.getHttpServer()).post('/orders').send(payload).expect(201);
      const second = await request(app.getHttpServer()).post('/orders').send(payload).expect(200);
      expect(second.body.id).toBe(first.body.id);
    });

    it('returns 409 when the key is reused with a different payload', async () => {
      const payload = body();
      await request(app.getHttpServer()).post('/orders').send(payload).expect(201);
      await request(app.getHttpServer()).post('/orders').send({ ...payload, amountCents: 1 }).expect(409);
    });

    it.each([
      ['missing idempotencyKey', { idempotencyKey: undefined }],
      ['short idempotencyKey', { idempotencyKey: 'short' }],
      ['bad characters in key', { idempotencyKey: 'bad key with spaces!' }],
      ['zero amount', { amountCents: 0 }],
      ['fractional amount', { amountCents: 1.5 }],
      ['string amount', { amountCents: 'lots' }],
      ['empty customer', { customerId: '' }],
      ['unknown field', { admin: true }],
    ])('rejects %s with 400', async (_name, over) => {
      await request(app.getHttpServer()).post('/orders').send(body(over)).expect(400);
    });
  });

  describe('GET /orders/:id', () => {
    it('reads back with strong consistency (primary)', async () => {
      const created = await request(app.getHttpServer()).post('/orders').send(body()).expect(201);
      const res = await request(app.getHttpServer()).get(`/orders/${created.body.id}?consistency=strong`).expect(200);
      expect(res.body.id).toBe(created.body.id);
    });

    it('reads with default (replica) consistency', async () => {
      const created = await request(app.getHttpServer()).post('/orders').send(body()).expect(201);
      await request(app.getHttpServer()).get(`/orders/${created.body.id}`).expect(200);
    });

    it('404 for unknown id, 400 for malformed id or consistency', async () => {
      await request(app.getHttpServer()).get('/orders/00000000-0000-4000-8000-000000000000').expect(404);
      await request(app.getHttpServer()).get('/orders/not-a-uuid').expect(400);
      await request(app.getHttpServer())
        .get('/orders/00000000-0000-4000-8000-000000000000?consistency=bogus')
        .expect(400);
    });
  });

  describe('GET /orders', () => {
    it('lists newest first with paging', async () => {
      for (let i = 0; i < 3; i++) await request(app.getHttpServer()).post('/orders').send(body()).expect(201);
      const res = await request(app.getHttpServer()).get('/orders?limit=2&offset=0&consistency=strong').expect(200);
      expect(res.body).toHaveLength(2);
      expect(new Date(res.body[0].createdAt).getTime()).toBeGreaterThanOrEqual(new Date(res.body[1].createdAt).getTime());
    });

    it('validates paging bounds', async () => {
      await request(app.getHttpServer()).get('/orders?limit=0').expect(400);
      await request(app.getHttpServer()).get('/orders?limit=101').expect(400);
      await request(app.getHttpServer()).get('/orders?offset=-1').expect(400);
    });
  });

  describe('health and metrics', () => {
    it('/health/live is ok', async () => {
      await request(app.getHttpServer()).get('/health/live').expect(200, { status: 'ok' });
    });

    it('/health/ready is ok with the primary reachable', async () => {
      const res = await request(app.getHttpServer()).get('/health/ready').expect(200);
      expect(res.body.status).toBe('ok');
      expect(res.body.info.database.status).toBe('up');
    });

    it('/metrics exposes db_tx metrics', async () => {
      const res = await request(app.getHttpServer()).get('/metrics').expect(200);
      expect(res.headers['content-type']).toContain('text/plain');
      expect(res.text).toContain('db_tx_duration_seconds_count');
      expect(res.text).toContain('db_tx_failures_total');
      expect(res.text).toContain('db_tx_retries_total');
    });
  });
});
