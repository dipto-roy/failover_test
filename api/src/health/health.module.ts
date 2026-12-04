import { Module } from '@nestjs/common';
import { TerminusModule } from '@nestjs/terminus';
import { HealthController } from './health.controller';
import { PrimaryDbIndicator } from './primary-db.indicator';

@Module({
  imports: [TerminusModule],
  controllers: [HealthController],
  providers: [PrimaryDbIndicator],
})
export class HealthModule {}
