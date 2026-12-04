import { PostgreSqlContainer, StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import { DataSource } from 'typeorm';
import { buildMigrationOptions } from '../../src/database/migration-config';

const IMAGE = process.env.TEST_POSTGRES_IMAGE ?? 'postgres:17-alpine';

export async function startPostgres(): Promise<StartedPostgreSqlContainer> {
  return new PostgreSqlContainer(IMAGE).withDatabase('appdb').withUsername('migrator').withPassword('test-pw').start();
}

export async function migrate(pg: StartedPostgreSqlContainer): Promise<void> {
  const ds = new DataSource(
    buildMigrationOptions({
      host: pg.getHost(),
      port: pg.getPort(),
      database: pg.getDatabase(),
      user: pg.getUsername(),
      password: pg.getPassword(),
    }),
  );
  await ds.initialize();
  try {
    await ds.runMigrations();
  } finally {
    await ds.destroy();
  }
}

/** Env for AppModule: every port points at the single test container. */
export function appEnv(pg: StartedPostgreSqlContainer): Record<string, string> {
  const port = String(pg.getPort());
  return {
    DB_HOST: pg.getHost(),
    DB_WRITE_PORT: port,
    DB_READ_PORT: port,
    DB_DIRECT_PORT: port,
    DB_USER: pg.getUsername(),
    DB_PASSWORD: pg.getPassword(),
    DB_NAME: pg.getDatabase(),
    DB_POOL_MAX: '5',
  };
}
