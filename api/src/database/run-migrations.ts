import 'reflect-metadata';
import { DataSource } from 'typeorm';
import { buildMigrationOptions, readMigrationEnv } from './migration-config';

async function main(): Promise<void> {
  const dataSource = new DataSource(buildMigrationOptions(readMigrationEnv(process.env)));
  await dataSource.initialize();
  try {
    const applied = await dataSource.runMigrations();
    console.log(`migrations applied: ${applied.length ? applied.map((m) => m.name).join(', ') : 'none (up to date)'}`);
  } finally {
    await dataSource.destroy();
  }
}

main().catch((err) => {
  console.error(`migration failed: ${err instanceof Error ? err.message : String(err)}`);
  process.exit(1);
});
