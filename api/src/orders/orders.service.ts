import { ConflictException, Injectable } from '@nestjs/common';
import { EntityManager } from 'typeorm';
import { DbRouter } from '../database/db-router.service';
import { TransactionRunner } from '../database/transaction-runner.service';
import { Consistency } from './orders.dto';
import { Order } from './order.entity';

export interface CreateOrderInput {
  readonly idempotencyKey: string;
  readonly customerId: string;
  readonly amountCents: number;
}

export interface CreateOrderResult {
  readonly order: Order;
  /** false when the idempotency key already existed (replay of an earlier request). */
  readonly created: boolean;
}

interface OrderRow {
  id: string;
  idempotency_key: string;
  customer_id: string;
  amount_cents: number;
  status: string;
  created_at: Date;
}

const COLUMNS = 'id, idempotency_key, customer_id, amount_cents, status, created_at';

const INSERT_SQL = `
  INSERT INTO orders (idempotency_key, customer_id, amount_cents)
  VALUES ($1, $2, $3)
  ON CONFLICT (idempotency_key) DO NOTHING
  RETURNING ${COLUMNS}`;

const SELECT_BY_KEY_SQL = `SELECT ${COLUMNS} FROM orders WHERE idempotency_key = $1`;

function toOrder(row: OrderRow): Order {
  return Object.assign(new Order(), {
    id: row.id,
    idempotencyKey: row.idempotency_key,
    customerId: row.customer_id,
    amountCents: row.amount_cents,
    status: row.status,
    createdAt: row.created_at,
  });
}

@Injectable()
export class OrdersService {
  constructor(
    private readonly tx: TransactionRunner,
    private readonly router: DbRouter,
  ) {}

  /**
   * Idempotent create. `ON CONFLICT DO NOTHING` is the in-transaction form of "treat unique
   * violation 23505 as success": a retry after an ambiguous COMMIT finds the committed row and
   * returns it instead of inserting a duplicate (a raised 23505 would abort the transaction).
   */
  create(input: CreateOrderInput): Promise<CreateOrderResult> {
    return this.tx.run(async (em) => {
      const inserted = await em.query(INSERT_SQL, [input.idempotencyKey, input.customerId, input.amountCents]);
      if (inserted.length > 0) {
        return { order: toOrder(inserted[0] as OrderRow), created: true };
      }
      return { order: await this.existing(em, input), created: false };
    });
  }

  findById(id: string, consistency: Consistency = 'eventual'): Promise<Order | null> {
    return this.read(consistency, (em) => em.getRepository(Order).findOneBy({ id }));
  }

  list(page: { limit: number; offset: number }, consistency: Consistency = 'eventual'): Promise<Order[]> {
    return this.read(consistency, (em) =>
      em.getRepository(Order).find({ order: { createdAt: 'DESC', id: 'DESC' }, take: page.limit, skip: page.offset }),
    );
  }

  private read<T>(consistency: Consistency, fn: (em: EntityManager) => Promise<T>): Promise<T> {
    return consistency === 'strong' ? this.router.withPrimary(fn) : this.router.withReplica(fn);
  }

  private async existing(em: EntityManager, input: CreateOrderInput): Promise<Order> {
    const rows: OrderRow[] = await em.query(SELECT_BY_KEY_SQL, [input.idempotencyKey]);
    const order = toOrder(rows[0]);
    if (order.customerId !== input.customerId || order.amountCents !== input.amountCents) {
      throw new ConflictException('idempotencyKey was already used with a different payload');
    }
    return order;
  }
}
