import { MetricsService } from './metrics.service';

describe('MetricsService', () => {
  let metrics: MetricsService;
  beforeEach(() => {
    metrics = new MetricsService();
  });

  it('exposes the three db_tx metrics in Prometheus text format', async () => {
    metrics.recordRetry('57P01');
    metrics.recordFailure();
    metrics.observeDuration(0.25);
    const text = await metrics.render();
    expect(text).toContain('db_tx_retries_total{code="57P01"} 1');
    expect(text).toContain('db_tx_failures_total 1');
    expect(text).toContain('db_tx_duration_seconds_count 1');
  });

  it('keeps retry counts per code', async () => {
    metrics.recordRetry('57P01');
    metrics.recordRetry('57P01');
    metrics.recordRetry('ECONNRESET');
    const text = await metrics.render();
    expect(text).toContain('db_tx_retries_total{code="57P01"} 2');
    expect(text).toContain('db_tx_retries_total{code="ECONNRESET"} 1');
  });

  it('uses an isolated registry per instance', async () => {
    metrics.recordFailure();
    const other = new MetricsService();
    expect(await other.render()).toContain('db_tx_failures_total 0');
  });

  it('reports the Prometheus content type', () => {
    expect(metrics.contentType).toContain('text/plain');
  });
});
