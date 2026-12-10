import { Body, Controller, Get, Param, Post } from '@nestjs/common';
import { SupplierAdapter } from './supplier.adapter';
import { SupplierOrderService } from './supplier-order.service';

@Controller('supplier')
export class SupplierController {
  constructor(
    private readonly supplier: SupplierAdapter,
    private readonly supplierOrders: SupplierOrderService
  ) {}

  @Get('articles')
  articles() {
    return this.supplier.listArticles();
  }

  @Get('stock')
  stock() {
    return this.supplier.listStock();
  }

  @Post('import-catalog')
  importCatalog(@Body() body: { sourcePath?: string }) {
    return this.supplier.importCatalog(body.sourcePath);
  }

  @Post('sync-stock')
  syncStock() {
    return this.supplier.syncStock();
  }

  @Get('purchase-orders')
  purchaseOrders() {
    return this.supplierOrders.listPurchaseOrders();
  }

  @Get('extra-purchase/catalog')
  extraPurchaseCatalog() {
    return this.supplierOrders.getExtraPurchaseCatalog();
  }

  @Post('purchase-orders/extra')
  generateExtraPurchaseOrder(@Body() body: {
    lines?: Array<{ stockItemId?: string; quantity?: number }>;
    comment?: string;
  }) {
    return this.supplierOrders.generateExtraFalkRossOrder({
      lines: (body.lines ?? []).map((line) => ({
        stockItemId: String(line.stockItemId ?? ''),
        quantity: Number(line.quantity ?? 0)
      })),
      comment: body.comment
    });
  }

  @Get('purchase-orders/:id')
  purchaseOrder(@Param('id') id: string) {
    return this.supplierOrders.getPurchaseOrder(id);
  }

  @Get('purchase-orders/:id/proof')
  purchaseOrderProof(@Param('id') id: string) {
    return this.supplierOrders.getPurchaseOrderProof(id);
  }

  @Post('purchase-orders/daily')
  generateDailyPurchaseOrder(@Body() body: { submit?: boolean; purchaseMode?: 'NORMAL' | 'SAFETY_STOCK' }) {
    return this.supplierOrders.generateDailyFalkRossOrder({
      submit: Boolean(body.submit),
      source: 'manual',
      purchaseMode: body.purchaseMode === 'NORMAL' ? 'NORMAL' : 'SAFETY_STOCK'
    });
  }

  @Post('purchase-orders/:id/half')
  planHalfPurchase(@Param('id') id: string) {
    return this.supplierOrders.planHalfPurchase(id);
  }

  @Post('purchase-orders/:id/budget')
  planPurchaseBudget(@Param('id') id: string, @Body() body: { budgetCents: number }) {
    return this.supplierOrders.planNormalPurchaseBudget(id, body?.budgetCents);
  }

  @Post('purchase-orders/:id/partial')
  preparePartialPurchase(@Param('id') id: string, @Body() body: { quantities: Record<string, number> }) {
    return this.supplierOrders.preparePartialNormalOrder(id, body?.quantities);
  }

  @Post('purchase-orders/:id/submit')
  submitPurchaseOrder(@Param('id') id: string) {
    return this.supplierOrders.submitPurchaseOrder(id);
  }
}
