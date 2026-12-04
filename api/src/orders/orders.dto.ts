import { Type } from 'class-transformer';
import { IsIn, IsInt, IsOptional, IsString, Length, Matches, Max, Min } from 'class-validator';

export const CONSISTENCY_LEVELS = ['eventual', 'strong'] as const;
export type Consistency = (typeof CONSISTENCY_LEVELS)[number];

export class CreateOrderDto {
  @IsString()
  @Length(8, 128)
  @Matches(/^[A-Za-z0-9_.:-]+$/, { message: 'idempotencyKey may contain only letters, digits and _ . : -' })
  idempotencyKey: string;

  @IsString()
  @Length(1, 64)
  customerId: string;

  @Type(() => Number)
  @IsInt()
  @Min(1)
  @Max(1_000_000_000)
  amountCents: number;
}

export class ReadOptionsDto {
  /** `strong` reads the primary (read-after-write); `eventual` (default) reads a replica. */
  @IsOptional()
  @IsIn(CONSISTENCY_LEVELS)
  consistency?: Consistency;
}

export class ListOrdersDto extends ReadOptionsDto {
  @IsOptional()
  @Type(() => Number)
  @IsInt()
  @Min(1)
  @Max(100)
  limit: number = 20;

  @IsOptional()
  @Type(() => Number)
  @IsInt()
  @Min(0)
  offset: number = 0;
}

