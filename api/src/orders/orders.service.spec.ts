import { ConflictException } from '@nestjs/common';
import { EntityManager } from 'typeorm';
import { DbRouter } from '../database/db-router.service';
import { TransactionRunner } from '../database/transaction-runner.service';
import { Order } from './order.entity';
import { OrdersService } from './orders.service';

const row = (over: Record<string, unknown> = {}) => ({
  id: '11111111-1111-4111-8111-111111111111',
  idempotency_key: 'key-0001',
  customer_id: 'cust-1',
  amount_cents: 1500,
  status: 'created',
  created_at: new Date('2026-12-04T00:00:00Z'),
  ...over,
});

const input = { idempotencyKey: 'key-0001', customerId: 'cust-1', amountCents: 1500 };

function setup() {
  const query = jest.fn();
  const em = { query } as unknown as EntityManager;
  const runner = { run: jest.fn(async (work: (m: EntityManager) => Promise<unknown>) => work(em)) };

  const repo = { findOneBy: jest.fn(), find: jest.fn() };
  const readEm = { getRepository: jest.fn(() => repo) } as unknown as EntityManager;
  const router = {
    withPrimary: jest.fn(async (fn: (m: EntityManager) => Promise<unknown>) => fn(readEm)),
    withReplica: jest.fn(async (fn: (m: EntityManager) => Promise<unknown>) => fn(readEm)),
  };
  const service = new OrdersService(runner as unknown as TransactionRunner, router as unknown as DbRouter);
  return { service, query, runner, router, repo };
}

describe('OrdersService.create', () => {
  it('inserts through the transaction runner and reports created=true', async () => {
    const { service, query, runner } = setup();
    query.mockResolvedValueOnce([row()]);
    const result = await service.create(input);
    expect(runner.run).toHaveBeenCalledTimes(1);
    expect(query).toHaveBeenCalledTimes(1);
    expect(query.mock.calls[0][0]).toMatch(/INSERT INTO orders[\s\S]*ON CONFLICT \(idempotency_key\) DO NOTHING/);
    expect(query.mock.calls[0][1]).toEqual(['key-0001', 'cust-1', 1500]);
    expect(result.created).toBe(true);
    expect(result.order).toBeInstanceOf(Order);
    expect(result.order).toMatchObject({ idempotencyKey: 'key-0001', customerId: 'cust-1', amountCents: 1500 });
  });

  it('treats a duplicate key with the same payload as success (created=false)', async () => {
    const { service, query } = setup();
    query.mockResolvedValueOnce([]).mockResolvedValueOnce([row()]);
    const result = await service.create(input);
    expect(result.created).toBe(false);
    expect(result.order.id).toBe('11111111-1111-4111-8111-111111111111');
    expect(query.mock.calls[1][0]).toMatch(/SELECT[\s\S]*FROM orders[\s\S]*idempotency_key = \$1/);
  });

  it('rejects a reused key with a different payload (409)', async () => {
    const { service, query } = setup();
    query.mockResolvedValueOnce([]).mockResolvedValueOnce([row({ amount_cents: 999 })]);
    await expect(service.create(input)).rejects.toBeInstanceOf(ConflictException);
  });

  it('rejects a reused key for a different customer (409)', async () => {
    const { service, query } = setup();
    query.mockResolvedValueOnce([]).mockResolvedValueOnce([row({ customer_id: 'someone-else' })]);
    await expect(service.create(input)).rejects.toBeInstanceOf(ConflictException);
  });

  it('propagates database errors untouched so the runner can classify them', async () => {
    const { service, query } = setup();
    const err = Object.assign(new Error('terminating connection'), { code: '57P01' });
    query.mockRejectedValueOnce(err);
    await expect(service.create(input)).rejects.toBe(err);
  });
});

describe('OrdersService reads', () => {
  const entity = Object.assign(new Order(), { id: 'abc' });

  it('reads from a replica by default', async () => {
    const { service, repo, router } = setup();
    repo.findOneBy.mockResolvedValue(entity);
    await expect(service.findById('abc')).resolves.toBe(entity);
    expect(router.withReplica).toHaveBeenCalledTimes(1);
    expect(router.withPrimary).not.toHaveBeenCalled();
    expect(repo.findOneBy).toHaveBeenCalledWith({ id: 'abc' });
  });

  it('reads from the primary when strong consistency is requested', async () => {
    const { service, repo, router } = setup();
    repo.findOneBy.mockResolvedValue(entity);
    await service.findById('abc', 'strong');
    expect(router.withPrimary).toHaveBeenCalledTimes(1);
    expect(router.withReplica).not.toHaveBeenCalled();
  });

  it('returns null when missing', async () => {
    const { service, repo } = setup();
    repo.findOneBy.mockResolvedValue(null);
    await expect(service.findById('nope')).resolves.toBeNull();
  });

  it('lists newest first from a replica with limit/offset', async () => {
    const { service, repo, router } = setup();
    repo.find.mockResolvedValue([entity]);
    await expect(service.list({ limit: 10, offset: 20 })).resolves.toEqual([entity]);
    expect(router.withReplica).toHaveBeenCalled();
    expect(repo.find).toHaveBeenCalledWith({ order: { createdAt: 'DESC', id: 'DESC' }, take: 10, skip: 20 });
  });

  it('lists from the primary when strong', async () => {
    const { service, repo, router } = setup();
    repo.find.mockResolvedValue([]);
    await service.list({ limit: 5, offset: 0 }, 'strong');
    expect(router.withPrimary).toHaveBeenCalled();
  });
});
