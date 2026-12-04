import { INestApplication } from '@nestjs/common';
import { StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import request from 'supertest';
import { bootApp } from '../support/boot-app';
import { migrate, startPostgres } from '../support/postgres';

describe('health when the database goes away (e2e)', () => {
  let pg: StartedPostgreSqlContainer;
  let app: INestApplication;
  const saved = { ...process.env };

  beforeAll(async () => {
    pg = await startPostgres();
    await migrate(pg);
    app = await bootApp(pg);
  });

  afterAll(async () => {
    await app?.close();
    process.env = saved;
  });

  it('readiness fails (503) but liveness stays ok, so Docker never restarts the app on failover', async () => {
    await request(app.getHttpServer()).get('/health/ready').expect(200);
    await pg.stop();
    const ready = await request(app.getHttpServer()).get('/health/ready').expect(503);
    expect(ready.body.status).toBe('error');
    expect(JSON.stringify(ready.body)).not.toContain(pg.getPassword());
    await request(app.getHttpServer()).get('/health/live').expect(200);
  });
});
