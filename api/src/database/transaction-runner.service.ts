import { HttpException, Inject, Injectable, Logger, Optional } from '@nestjs/common';
import { DataSource, EntityManager } from 'typeorm';
import { withTimeout } from '../common/with-timeout';
import { MetricsService } from '../metrics/metrics.service';
import { backoffDelay } from './backoff';
import { errorCode, isTransient } from './transient-error';

export const TX_RUNNER_OPTIONS = Symbol('TX_RUNNER_OPTIONS');
export const DEFAULT_TX_BUDGET_MS = 30_000; // > RTO of 30 s
const MIN_ATTEMPT_MS = 1_000; // an attempt always gets at least this long, even when the budget is nearly spent

export interface TransactionRunnerOptions {
  readonly budgetMs: number;
  readonly now: () => number;
  readonly sleep: (ms: number) => Promise<void>;
  readonly random: () => number;
}

export interface RunOptions {
  readonly budgetMs?: number;
}

const defaultOptions: TransactionRunnerOptions = {
  budgetMs: DEFAULT_TX_BUDGET_MS,
  now: () => Date.now(),
  sleep: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
  random: Math.random,
};

/**
 * Runs a unit of work in a transaction and retries the WHOLE unit on transient errors
 * (failover, restart, deadlock) until the time budget is spent.
 *
 * Because a connection can drop during COMMIT, `work` MUST be idempotent (see OrdersService).
 * Retries live here only — never in a global HTTP interceptor.
 */
@Injectable()
export class TransactionRunner {
  private readonly logger = new Logger(TransactionRunner.name);
  private readonly options: TransactionRunnerOptions;

  constructor(
    private readonly dataSource: DataSource,
    private readonly metrics: MetricsService,
    @Optional() @Inject(TX_RUNNER_OPTIONS) options?: Partial<TransactionRunnerOptions>,
  ) {
    this.options = { ...defaultOptions, ...options };
  }

  async run<T>(work: (em: EntityManager) => Promise<T>, opts: RunOptions = {}): Promise<T> {
    const { now, sleep, random } = this.options;
    const budgetMs = opts.budgetMs ?? this.options.budgetMs;
    const started = now();
    try {
      for (let attempt = 1; ; attempt++) {
        try {
          // Each attempt is capped by the remaining budget so one hung attempt cannot overshoot it.
          const remaining = Math.max(budgetMs - (now() - started), MIN_ATTEMPT_MS);
          return await withTimeout(
            this.dataSource.transaction((em) => work(em)),
            remaining,
          );
        } catch (err) {
          const code = errorCode(err);
          const delay = backoffDelay(attempt, random);
          if (!isTransient(err) || now() - started + delay >= budgetMs) {
            // Business exceptions (e.g. 409 from the idempotency check) are not database failures.
            if (!(err instanceof HttpException)) this.metrics.recordFailure();
            throw err;
          }
          this.metrics.recordRetry(code);
          this.logger.warn(`transient DB error code=${code} attempt=${attempt}; retrying in ${delay} ms`);
          await sleep(delay);
        }
      }
    } finally {
      this.metrics.observeDuration((now() - started) / 1000);
    }
  }
}
