import { DataSourceOptions } from 'typeorm';
import { CreateOrders1733270400000 } from '../migrations/1733270400000-create-orders';

export interface MigrationEnv {
  readonly host: string;
  readonly port: number;
  readonly database: string;
  readonly user: string;
  readonly password: string;
}

const REQUIRED = ['DB_HOST', 'DB_NAME', 'DB_MIGRATOR_USER', 'DB_MIGRATOR_PASSWORD'] as const;
const DEFAULT_DIRECT_PORT = 5002;

/** Migrations run as `migrator` straight to the primary on :5002 (bypasses PgBouncer; DDL, advisory locks). */
export function readMigrationEnv(raw: Record<string, string | undefined>): MigrationEnv {
  const missing = REQUIRED.filter((k) => !raw[k]);
  if (missing.length > 0) throw new Error(`Missing migration environment variables: ${missing.join(', ')}`);
  const port = Number(raw.DB_DIRECT_PORT ?? DEFAULT_DIRECT_PORT);
  if (!Number.isInteger(port) || port < 1 || port > 65535) throw new Error('Invalid DB_DIRECT_PORT');
  return {
    host: raw.DB_HOST as string,
    port,
    database: raw.DB_NAME as string,
    user: raw.DB_MIGRATOR_USER as string,
    password: raw.DB_MIGRATOR_PASSWORD as string,
  };
}

export const MIGRATIONS = [CreateOrders1733270400000];

export function buildMigrationOptions(env: MigrationEnv): DataSourceOptions {
  return {
    type: 'postgres',
    host: env.host,
    port: env.port,
    username: env.user,
    password: env.password,
    database: env.database,
    migrations: MIGRATIONS,
    migrationsTransactionMode: 'each',
    synchronize: false,
    extra: { application_name: 'migrate', connectionTimeoutMillis: 5000 },
  };
}
