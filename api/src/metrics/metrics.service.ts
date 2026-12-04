import { Injectable } from '@nestjs/common';
import { Counter, Histogram, Registry, collectDefaultMetrics } from 'prom-client';

@Injectable()
export class MetricsService {
  private readonly registry = new Registry();
  private readonly retries: Counter<'code'>;
  private readonly failures: Counter;
  private readonly duration: Histogram;

  constructor() {
    collectDefaultMetrics({ register: this.registry });
    this.retries = new Counter({
      name: 'db_tx_retries_total',
      help: 'Transactions retried after a transient database error',
      labelNames: ['code'],
      registers: [this.registry],
    });
    this.failures = new Counter({
      name: 'db_tx_failures_total',
      help: 'Transactions that failed permanently (non-transient error or retry budget spent)',
      registers: [this.registry],
    });
    this.duration = new Histogram({
      name: 'db_tx_duration_seconds',
      help: 'Wall time of a transaction including retries',
      buckets: [0.005, 0.01, 0.05, 0.1, 0.5, 1, 2, 5, 10, 30],
      registers: [this.registry],
    });
    this.failures.inc(0);
  }

  get contentType(): string {
    return this.registry.contentType;
  }

  recordRetry(code: string): void {
    this.retries.inc({ code });
  }

  recordFailure(): void {
    this.failures.inc();
  }

  observeDuration(seconds: number): void {
    this.duration.observe(seconds);
  }

  render(): Promise<string> {
    return this.registry.metrics();
  }
}
