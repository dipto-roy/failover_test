import { Body, Controller, Get, HttpCode, NotFoundException, Param, ParseUUIDPipe, Post, Query, Res } from '@nestjs/common';
import type { Response } from 'express';
import { Order } from './order.entity';
import { CreateOrderDto, ListOrdersDto, ReadOptionsDto } from './orders.dto';
import { OrdersService } from './orders.service';

@Controller('orders')
export class OrdersController {
  constructor(private readonly orders: OrdersService) {}

  /** 201 on first write, 200 when an idempotent replay returns the existing order. */
  @Post()
  @HttpCode(201)
  async create(@Body() dto: CreateOrderDto, @Res({ passthrough: true }) res: Response): Promise<Order> {
    const { order, created } = await this.orders.create(dto);
    if (!created) res.status(200);
    return order;
  }

  /** Default reads a replica (may lag by ms). `?consistency=strong` reads the primary (read-after-write). */
  @Get(':id')
  async findOne(@Param('id', new ParseUUIDPipe()) id: string, @Query() q: ReadOptionsDto): Promise<Order> {
    const order = await this.orders.findById(id, q.consistency);
    if (!order) throw new NotFoundException(`order ${id} not found`);
    return order;
  }

  @Get()
  list(@Query() q: ListOrdersDto): Promise<Order[]> {
    return this.orders.list({ limit: q.limit, offset: q.offset }, q.consistency);
  }
}
