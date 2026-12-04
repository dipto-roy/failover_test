import { Injectable } from '@nestjs/common';
import { DataSource, EntityManager, QueryRunner } from 'typeorm';

/**
 * Explicit routing for paths where the default (reads → replica) is wrong,
 * e.g. read-after-write. Callers of primary()/replica() MUST release the runner.
 */
@Injectable()
export class DbRouter {
  constructor(private readonly dataSource: DataSource) {}

  primary(): QueryRunner {
    return this.dataSource.createQueryRunner('master');
  }

  replica(): QueryRunner {
    return this.dataSource.createQueryRunner('slave');
  }

  withPrimary<T>(fn: (em: EntityManager) => Promise<T>): Promise<T> {
    return this.with(this.primary(), fn);
  }

  withReplica<T>(fn: (em: EntityManager) => Promise<T>): Promise<T> {
    return this.with(this.replica(), fn);
  }

  private async with<T>(runner: QueryRunner, fn: (em: EntityManager) => Promise<T>): Promise<T> {
    try {
      return await fn(runner.manager);
    } finally {
      await runner.release();
    }
  }
}
