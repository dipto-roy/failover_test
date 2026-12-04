import * as Joi from 'joi';

export interface AppEnv {
  PORT: number;
  DB_HOST: string;
  DB_WRITE_PORT: number;
  DB_READ_PORT: number;
  DB_DIRECT_PORT: number;
  DB_USER: string;
  DB_PASSWORD: string;
  DB_NAME: string;
  DB_POOL_MAX: number;
  TX_BUDGET_MS: number;
}

const port = Joi.number().port();

export const appEnvSchema = Joi.object<AppEnv>({
  PORT: port.default(3000),
  DB_HOST: Joi.string().required(),
  DB_WRITE_PORT: port.default(5000),
  DB_READ_PORT: port.default(5001),
  DB_DIRECT_PORT: port.default(5002),
  DB_USER: Joi.string().required(),
  DB_PASSWORD: Joi.string().required(),
  DB_NAME: Joi.string().required(),
  DB_POOL_MAX: Joi.number().integer().min(1).max(100).default(15),
  TX_BUDGET_MS: Joi.number().integer().min(1000).default(30000),
}).unknown(true);

/** Validates raw env at boot. Error text lists keys only, never values (no secret leakage). */
export function validateEnv(raw: Record<string, unknown>): AppEnv {
  const { value, error } = appEnvSchema.validate(raw, { abortEarly: false, convert: true });
  if (error) {
    const problems = error.details.map((d) => `${d.path.join('.')}: ${d.type}`).join('; ');
    throw new Error(`Invalid environment configuration — ${problems}`);
  }
  return value as AppEnv;
}
