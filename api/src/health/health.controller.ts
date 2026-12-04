import { Controller, Get } from '@nestjs/common';
import { HealthCheck, HealthCheckResult, HealthCheckService } from '@nestjs/terminus';
import { PrimaryDbIndicator } from './primary-db.indicator';

@Controller('health')
export class HealthController {
  constructor(
    private readonly health: HealthCheckService,
    private readonly primaryDb: PrimaryDbIndicator,
  ) {}

  /** Process only. Docker healthcheck uses this so a DB failover never restarts app containers. */
  @Get('live')
  live(): { status: 'ok' } {
    return { status: 'ok' };
  }

  @Get('ready')
  @HealthCheck()
  ready(): Promise<HealthCheckResult> {
    return this.health.check([() => this.primaryDb.isHealthy('database')]);
  }
}
