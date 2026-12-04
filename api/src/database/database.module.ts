import { Global, Module } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { TypeOrmModule } from '@nestjs/typeorm';
import { DbRouter } from './db-router.service';
import { DEFAULT_TX_BUDGET_MS, TX_RUNNER_OPTIONS, TransactionRunner } from './transaction-runner.service';
import { buildTypeOrmOptions } from './typeorm.config';

/** Designed to be copied into a real application unchanged. Needs ConfigModule (global) + MetricsService. */
@Global()
@Module({
  imports: [
    TypeOrmModule.forRootAsync({
      inject: [ConfigService],
      useFactory: (cfg: ConfigService) =>
        buildTypeOrmOptions({
          host: cfg.getOrThrow<string>('DB_HOST'),
          writePort: cfg.getOrThrow<number>('DB_WRITE_PORT'),
          readPort: cfg.getOrThrow<number>('DB_READ_PORT'),
          user: cfg.getOrThrow<string>('DB_USER'),
          password: cfg.getOrThrow<string>('DB_PASSWORD'),
          database: cfg.getOrThrow<string>('DB_NAME'),
          poolMax: cfg.getOrThrow<number>('DB_POOL_MAX'),
        }),
    }),
  ],
  providers: [
    {
      provide: TX_RUNNER_OPTIONS,
      inject: [ConfigService],
      useFactory: (cfg: ConfigService) => ({ budgetMs: cfg.get<number>('TX_BUDGET_MS') ?? DEFAULT_TX_BUDGET_MS }),
    },
    TransactionRunner,
    DbRouter,
  ],
  exports: [TransactionRunner, DbRouter],
})
export class DatabaseModule {
}
