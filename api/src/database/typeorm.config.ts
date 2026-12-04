import { Logger } from '@nestjs/common';
import { TypeOrmModuleOptions } from '@nestjs/typeorm';
import { errorCode } from './transient-error';

const poolLogger = new Logger('DbPool');

export interface DbConnectionEnv {
  readonly host: string;
  readonly writePort: number;
  readonly readPort: number;
  readonly user: string;
  readonly password: string;
  readonly database: string;
  readonly poolMax: number;
}

/** TypeORM options: writes → :5000 (primary via PgBouncer), reads → :5001 (lag-aware replicas). */
export function buildTypeOrmOptions(env: DbConnectionEnv): TypeOrmModuleOptions {
  const credentials = { username: env.user, password: env.password, database: env.database };
  return {
    type: 'postgres',
    replication: {
      master: { host: env.host, port: env.writePort, ...credentials },
      slaves: [{ host: env.host, port: env.readPort, ...credentials }],
    },
    extra: {
      max: env.poolMax,
      connectionTimeoutMillis: 5000,
      idleTimeoutMillis: 30000,
      keepAlive: true,
      query_timeout: 35000, // client-side guard; the server-side timeout is role-level
      application_name: 'api',
    },
    // Idle-client errors (e.g. a node dying during failover) are otherwise invisible.
    poolErrorHandler: (err: unknown) => poolLogger.warn(`pool error code=${errorCode(err)}`),
    // The app role is least-privilege: never attempt CREATE EXTENSION at connect.
    installExtensions: false,
    synchronize: false,
    migrationsRun: false,
    autoLoadEntities: true,
  };
}
