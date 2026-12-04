import { INestApplication } from '@nestjs/common';
import { Test } from '@nestjs/testing';
import { StartedPostgreSqlContainer } from '@testcontainers/postgresql';
import { configureApp } from '../../src/configure-app';
import { appEnv } from './postgres';

/**
 * ConfigModule.forRoot validates process.env when app.module is first imported, so the
 * environment must be set BEFORE the import — hence the dynamic import here.
 */
export async function bootApp(pg: StartedPostgreSqlContainer): Promise<INestApplication> {
  Object.assign(process.env, appEnv(pg));
  const { AppModule } = await import('../../src/app.module');
  const moduleRef = await Test.createTestingModule({ imports: [AppModule] }).compile();
  const app = configureApp(moduleRef.createNestApplication());
  await app.init();
  return app;
}
