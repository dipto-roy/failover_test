import { Inject, Injectable, Logger, Optional } from '@nestjs/common';
import { HealthIndicatorResult, HealthIndicatorService } from '@nestjs/terminus';
import { DbRouter } from '../database/db-router.service';
import { errorCode } from '../database/transient-error';
import { TimeoutError, withTimeout } from '../common/with-timeout';

export const READINESS_TIMEOUT_MS = Symbol('READINESS_TIMEOUT_MS');
const DEFAULT_TIMEOUT_MS = 1000;

/** Readiness probe: `SELECT 1` on the primary. Replica loss is irrelevant (reads fall back to primary). */
@Injectable()
export class PrimaryDbIndicator {
  private readonly logger = new Logger(PrimaryDbIndicator.name);

  constructor(
    private readonly router: DbRouter,
    private readonly indicators: HealthIndicatorService,
    @Optional() @Inject(READINESS_TIMEOUT_MS) private readonly timeoutMs: number = DEFAULT_TIMEOUT_MS,
  ) {}

  async isHealthy(key: string): Promise<HealthIndicatorResult> {
    const indicator = this.indicators.check(key);
    try {
      await withTimeout(
        this.router.withPrimary((em) => em.query('SELECT 1')),
        this.timeoutMs,
      );
      return indicator.up();
    } catch (err) {
      // Detail goes to the server log only; the probe response stays generic.
      this.logger.warn(`primary readiness check failed: code=${errorCode(err)} type=${(err as Error)?.name ?? 'unknown'}`);
      return indicator.down({ message: err instanceof TimeoutError ? 'timeout' : 'unreachable' });
    }
  }
}
