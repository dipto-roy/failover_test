import { MigrationInterface, QueryRunner } from 'typeorm';

export class CreateOrders1733270400000 implements MigrationInterface {
  name = 'CreateOrders1733270400000';

  async up(qr: QueryRunner): Promise<void> {
    await qr.query(`
      CREATE TABLE orders (
        id              uuid        PRIMARY KEY DEFAULT gen_random_uuid(),
        idempotency_key text        NOT NULL,
        customer_id     text        NOT NULL,
        amount_cents    integer     NOT NULL CHECK (amount_cents > 0),
        status          text        NOT NULL DEFAULT 'created',
        created_at      timestamptz NOT NULL DEFAULT now(),
        CONSTRAINT orders_idempotency_key_key UNIQUE (idempotency_key)
      )`);
    await qr.query('CREATE INDEX orders_created_at_idx ON orders (created_at DESC, id DESC)');
  }

  async down(qr: QueryRunner): Promise<void> {
    await qr.query('DROP TABLE orders');
  }
}
