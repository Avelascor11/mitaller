import { BadRequestException, Injectable, NotFoundException, UnauthorizedException } from '@nestjs/common';
import { ConfigService } from '@nestjs/config';
import { ActivityService } from '../activity/activity.service';
import { PrismaService } from '../prisma/prisma.service';
import { SendcloudAdapter } from '../sendcloud/sendcloud.adapter';
import { LabelPrinterService } from './label-printer.service';
import { ShopifyAdapter } from '../shopify/shopify.adapter';

@Injectable()
export class ShipmentsService {
  /** Orders currently creating a label. Prevents concurrent double-create (Railway = single instance). */
  private readonly labelInFlight = new Set<string>();

  constructor(
    private readonly prisma: PrismaService,
    private readonly sendcloud: SendcloudAdapter,
    private readonly activity: ActivityService,
    private readonly labelPrinter: LabelPrinterService,
    private readonly shopify: ShopifyAdapter,
    private readonly config: ConfigService
  ) {}

  findAll() {
    return this.prisma.shipment.findMany({ include: { order: true }, orderBy: { createdAt: 'desc' } });
  }

  findOne(id: string) {
    return this.prisma.shipment.findUniqueOrThrow({ where: { id }, include: { order: true } });
  }

  async listShippingMethods() {
    return this.sendcloud.listShippingMethods();
  }

  async findPrintQueue(token?: string) {
    this.assertPrintAgentToken(token);
    const printedLogs = await this.prisma.activityLog.findMany({
      where: { entityType: 'Shipment', action: 'LABEL_PRINTED' },
      select: { entityId: true },
      distinct: ['entityId']
    });
    const printedIds = printedLogs.map((log) => log.entityId);
    const shipments = await this.prisma.shipment.findMany({
      where: {
        status: 'LABEL_CREATED',
        labelUrl: { not: null },
        id: { notIn: printedIds }
      },
      include: { order: { include: { items: true } } },
      orderBy: { createdAt: 'desc' },
      take: 100
    });

    // Orders that already have a PRINTED label — any LABEL_CREATED dupe for them
    // must be suppressed (cross-poll duplicate: 1st label printed, 2nd appears later).
    const ordersWithPrinted = new Set(
      (await this.prisma.shipment.findMany({
        where: { provider: 'SENDCLOUD', status: 'PRINTED', orderId: { in: shipments.map((s) => s.orderId) } },
        select: { orderId: true },
        distinct: ['orderId']
      })).map((s) => s.orderId)
    );

    // Deduplicate: one shipment per order (most recent), mark older/dupe rows as printed
    const seenOrders = new Map<string, typeof shipments[0]>();
    const duplicates: string[] = [];
    for (const shipment of shipments) {
      if (ordersWithPrinted.has(shipment.orderId) || seenOrders.has(shipment.orderId)) {
        duplicates.push(shipment.id);
      } else {
        seenOrders.set(shipment.orderId, shipment);
      }
    }
    // Auto-mark duplicates so they never re-appear
    if (duplicates.length) {
      await Promise.all(duplicates.map((id) =>
        this.activity.log({ entityType: 'Shipment', entityId: id, action: 'LABEL_PRINTED', message: 'Auto-suprimido: duplicado', metadataJson: { duplicate: true } })
      ));
    }

    const candidates = [...seenOrders.values()].sort((a, b) => a.createdAt.getTime() - b.createdAt.getTime()).slice(0, 25);

    // Atomic claim: flip LABEL_CREATED -> PRINTED per row. Only the poll whose
    // updateMany affects 1 row owns it. Concurrent polls (duplicate print agents)
    // get count 0 and skip, so a label can never be handed out twice.
    const deduped: typeof candidates = [];
    for (const shipment of candidates) {
      const claim = await this.prisma.shipment.updateMany({
        where: { id: shipment.id, status: 'LABEL_CREATED' },
        data: { status: 'PRINTED' }
      });
      if (claim.count === 1) deduped.push(shipment);
    }

    return deduped.map((shipment) => ({
      id: shipment.id,
      orderNumber: shipment.order.orderNumber,
      customerName: shipment.order.customerName,
      labelUrl: shipment.labelUrl,
      trackingNumber: shipment.trackingNumber,
      carrier: shipment.carrier,
      createdAt: shipment.createdAt,
      itemCount: shipment.order.items.reduce((total, item) => total + item.quantity, 0),
      items: shipment.order.items.map((item) => ({
        title: item.title,
        quantity: item.quantity,
        variantTitle: item.variantTitle
      }))
    }));
  }

  async releasePrint(id: string, token?: string) {
    this.assertPrintAgentToken(token);
    const printed = await this.prisma.activityLog.findFirst({
      where: { entityType: 'Shipment', entityId: id, action: 'LABEL_PRINTED' }
    });
    if (printed) return { ok: false };
    const result = await this.prisma.shipment.updateMany({
      where: { id, status: 'PRINTED', labelUrl: { not: null } },
      data: { status: 'LABEL_CREATED' }
    });
    return { ok: result.count > 0 };
  }

  async markPrinted(id: string, token?: string, result?: unknown) {
    this.assertPrintAgentToken(token);
    const shipment = await this.prisma.shipment.update({
      where: { id },
      data: { status: 'PRINTED' },
      include: { order: true }
    });
    await this.activity.log({
      entityType: 'Shipment',
      entityId: shipment.id,
      action: 'LABEL_PRINTED',
      message: `Etiqueta impresa para ${shipment.order.orderNumber}`,
      metadataJson: result ?? {}
    });
    return { ok: true, shipmentId: shipment.id, orderNumber: shipment.order.orderNumber };
  }

  async createLabelForOrder(orderId: string) {
    const order = await this.prisma.order.findFirstOrThrow({
      where: { OR: [{ id: orderId }, { orderNumber: orderId }] },
      include: { items: true, shipments: { orderBy: { createdAt: 'desc' } } }
    });

    // Idempotency: a SENDCLOUD label in any live state means it already exists.
    // Includes PRINTED — without it, a 2nd request after the 1st label is printed
    // would create a duplicate physical label.
    const existing = order.shipments.find(
      (s) => s.provider === 'SENDCLOUD' && s.labelUrl && ['LABEL_CREATED', 'PRINTED'].includes(s.status)
    );
    if (existing) return { ...existing, printResult: { skipped: true, reason: 'label already exists' } };

    // Concurrency guard: reject overlapping creates for the same order so two
    // near-simultaneous taps/retries can't both reach sendcloud.createShipment.
    if (this.labelInFlight.has(order.id)) {
      const current = await this.prisma.shipment.findFirst({
        where: { orderId: order.id, provider: 'SENDCLOUD', status: { in: ['LABEL_CREATED', 'PRINTED'] } },
        orderBy: { createdAt: 'desc' }
      });
      if (current) return { ...current, printResult: { skipped: true, reason: 'label creation in progress' } };
      throw new BadRequestException('Creación de etiqueta en curso, espera un momento.');
    }
    this.labelInFlight.add(order.id);

    try {
      // Older versions could save an unsuccessful announcement as LABEL_CREATED.
      // Check the existing parcel before requesting another billable label.
      const unfinished = order.shipments.find((s) => s.provider === 'SENDCLOUD' &&
        ['LABEL_CREATED', 'PARCEL_CREATED', 'PENDING'].includes(s.status) && !s.labelUrl);
      if (unfinished) {
        if (!unfinished.sendcloudParcelId) {
          throw new BadRequestException('El envío anterior no tiene referencia de Sendcloud. Revisa el envío antes de generar otra etiqueta.');
        }
        const remote = await this.sendcloud.createLabel(unfinished.sendcloudParcelId);
        if (remote.labelUrl) {
          const recovered = await this.prisma.shipment.update({
            where: { id: unfinished.id },
            data: { labelUrl: remote.labelUrl, status: 'LABEL_CREATED' }
          });
          await this.prisma.order.update({ where: { id: order.id }, data: { operationalStatus: 'LABEL_CREATED' } });
          await this.activity.log({ entityType: 'Shipment', entityId: recovered.id, action: 'LABEL_CREATED',
            message: `Etiqueta recuperada para ${order.orderNumber}` });
          return { ...recovered, printResult: await this.labelPrinter.printLabel(remote.labelUrl, order.orderNumber) };
        }
        if (Number(remote.statusId) !== 1002 && !/announcement failed/i.test(remote.statusMessage ?? '')) {
          throw new BadRequestException('Sendcloud todavía no tiene el PDF del envío anterior. Espera un momento y vuelve a intentarlo para evitar duplicados.');
        }
        await this.prisma.shipment.update({ where: { id: unfinished.id }, data: { status: 'ERROR' } });
      }

      // Re-check inside the lock — another request may have just finished.
      const justCreated = await this.prisma.shipment.findFirst({
        where: { orderId: order.id, provider: 'SENDCLOUD', status: { in: ['LABEL_CREATED', 'PRINTED'] }, labelUrl: { not: null } },
        orderBy: { createdAt: 'desc' }
      });
      if (justCreated) return { ...justCreated, printResult: { skipped: true, reason: 'label already exists' } };

      const label = await this.sendcloud.createShipment(order);
      const shipment = await this.prisma.shipment.create({
        data: {
          orderId: order.id,
          provider: 'SENDCLOUD',
          sendcloudParcelId: label.parcelId,
          trackingNumber: label.trackingNumber ?? null,
          trackingUrl: label.trackingUrl ?? null,
          carrier: label.carrier,
          labelUrl: label.labelUrl,
          cost: label.cost ?? null,
          costCurrency: label.costCurrency ?? null,
          status: label.labelUrl ? 'LABEL_CREATED' : 'PARCEL_CREATED'
        }
      });
      if (!label.labelUrl) {
        throw new BadRequestException('Sendcloud ha creado el envío y el PDF aún no está disponible. Vuelve a pulsar Crear etiqueta para recuperar el mismo envío.');
      }
      await this.prisma.order.update({ where: { id: order.id }, data: { operationalStatus: 'LABEL_CREATED' } });
      const printResult = await this.labelPrinter.printLabel(label.labelUrl, order.orderNumber);
      await this.activity.log({
        entityType: 'Shipment',
        entityId: shipment.id,
        action: 'LABEL_CREATED',
        message: `Etiqueta creada para ${order.orderNumber}`,
        metadataJson: { label, printResult }
      });
      // If server printed directly, mark printed so print agent doesn't re-print
      if (printResult && !(printResult as any).skipped && !(printResult as any).error) {
        await this.activity.log({
          entityType: 'Shipment',
          entityId: shipment.id,
          action: 'LABEL_PRINTED',
          message: `Etiqueta impresa en servidor para ${order.orderNumber}`,
          metadataJson: { printResult }
        });
      }
      return { ...shipment, printResult };
    } finally {
      this.labelInFlight.delete(order.id);
    }
  }

  async finalizeWithoutLabel(orderId: string) {
    const order = await this.prisma.order.findFirstOrThrow({
      where: { OR: [{ id: orderId }, { orderNumber: orderId }] },
      include: { shipments: { orderBy: { createdAt: 'desc' } } }
    });
    const existing = order.shipments.find((shipment) => shipment.provider === 'MANUAL' && shipment.status === 'DELIVERED');
    const shipment = existing
      ? await this.prisma.shipment.update({
        where: { id: existing.id },
        data: { status: 'DELIVERED' }
      })
      : await this.prisma.shipment.create({
        data: {
          orderId: order.id,
          provider: 'MANUAL',
          carrier: 'Sin etiqueta',
          status: 'DELIVERED'
        }
      });

    await this.prisma.order.update({
      where: { id: order.id },
      data: {
        operationalStatus: 'SHIPPED',
        fulfillmentStatus: 'fulfilled'
      }
    });

    await this.activity.log({
      entityType: 'Shipment',
      entityId: shipment.id,
      action: 'FINALIZED_WITHOUT_LABEL',
      message: `Pedido ${order.orderNumber} finalizado sin etiqueta`
    });

    return { ...shipment, order: { ...order, operationalStatus: 'SHIPPED', fulfillmentStatus: 'fulfilled' } };
  }

  async finalizeCreatedLabel(orderId: string) {
    const order = await this.prisma.order.findFirstOrThrow({
      where: { OR: [{ id: orderId }, { orderNumber: orderId }] },
      include: { shipments: { orderBy: { createdAt: 'desc' } } }
    });
    const existing = order.shipments.find((shipment) =>
      shipment.provider === 'SENDCLOUD' && ['LABEL_CREATED', 'PRINTED'].includes(shipment.status)
    );
    if (!existing) throw new BadRequestException('Este pedido no tiene una etiqueta creada para finalizar.');

    const shipment = await this.prisma.shipment.update({
      where: { id: existing.id },
      data: { status: 'IN_TRANSIT' }
    });

    await this.prisma.order.update({
      where: { id: order.id },
      data: {
        operationalStatus: 'SHIPPED',
        fulfillmentStatus: 'fulfilled'
      }
    });

    const shopifyResult = shipment.trackingNumber
      ? await this.shopify.updateFulfillmentTracking(
        order.shopifyOrderId,
        shipment.trackingNumber,
        shipment.carrier ?? 'Correos'
      )
      : { mode: 'skipped', note: 'Etiqueta finalizada manualmente sin tracking escaneado.' };

    await this.activity.log({
      entityType: 'Shipment',
      entityId: shipment.id,
      action: 'FINALIZED_CREATED_LABEL',
      message: `Pedido ${order.orderNumber} finalizado con etiqueta creada`,
      metadataJson: { trackingNumber: shipment.trackingNumber, shopifyResult }
    });

    return { ...shipment, order: { ...order, operationalStatus: 'SHIPPED', fulfillmentStatus: 'fulfilled' }, shopifyResult };
  }

  async confirmLabelScan(orderId: string, barcode?: string, photoBase64?: string) {
    const cleanBarcode = barcode?.trim();
    if (!cleanBarcode) {
      throw new BadRequestException('Escanea o introduce el numero de barras de la etiqueta.');
    }

    const order = await this.prisma.order.findFirstOrThrow({
      where: { OR: [{ id: orderId }, { orderNumber: orderId }] },
      include: { shipments: { orderBy: { createdAt: 'desc' } } }
    });
    const existingShipment = order.shipments[0];
    const photoBytes = this.decodePhoto(photoBase64);
    const photoData = photoBytes
      ? { packagePhoto: Uint8Array.from(photoBytes), packagePhotoAt: new Date() }
      : {};
    const shipment = existingShipment
      ? await this.prisma.shipment.update({
        where: { id: existingShipment.id },
        data: {
          trackingNumber: cleanBarcode,
          status: 'IN_TRANSIT',
          ...photoData
        }
      })
      : await this.prisma.shipment.create({
        data: {
          orderId: order.id,
          provider: 'SENDCLOUD',
          trackingNumber: cleanBarcode,
          status: 'IN_TRANSIT',
          ...photoData
        }
      });

    await this.prisma.order.update({
      where: { id: order.id },
      data: {
        operationalStatus: 'SHIPPED',
        fulfillmentStatus: 'fulfilled'
      }
    });

    const shopifyResult = await this.shopify.updateFulfillmentTracking(
      order.shopifyOrderId,
      cleanBarcode,
      shipment.carrier ?? 'Correos'
    );

    await this.activity.log({
      entityType: 'Shipment',
      entityId: shipment.id,
      action: 'LABEL_BARCODE_SCANNED',
      message: `Etiqueta ${cleanBarcode} leida para ${order.orderNumber}`,
      metadataJson: { barcode: cleanBarcode, shopifyResult }
    });

    return {
      ...shipment,
      trackingNumber: cleanBarcode,
      order: {
        ...order,
        operationalStatus: 'SHIPPED',
        fulfillmentStatus: 'fulfilled'
      },
      shopifyResult
    };
  }

  async savePackagePhoto(orderId: string, photoBase64: string) {
    const bytes = this.decodePhoto(photoBase64);
    if (!bytes) throw new BadRequestException('Foto vacia o invalida');
    const order = await this.prisma.order.findFirstOrThrow({
      where: { OR: [{ id: orderId }, { orderNumber: orderId }] },
      include: { shipments: { orderBy: { createdAt: 'desc' } } }
    });
    const existing = order.shipments[0];
    if (!existing) throw new BadRequestException('Crea/escanea una etiqueta antes de guardar la foto.');
    const bytesArray = Uint8Array.from(bytes);
    const shipment = await this.prisma.shipment.update({
      where: { id: existing.id },
      data: { packagePhoto: bytesArray, packagePhotoAt: new Date() }
    });
    return { ok: true, shipmentId: shipment.id };
  }

  async getPackagePhoto(id: string): Promise<Buffer> {
    const shipment = await this.prisma.shipment.findUnique({
      where: { id },
      select: { packagePhoto: true }
    });
    if (!shipment?.packagePhoto) throw new NotFoundException('Sin foto');
    return Buffer.from(shipment.packagePhoto as Buffer);
  }

  async requestReprintByOrder(orderId: string) {
    const order = await this.prisma.order.findFirst({
      where: { OR: [{ id: orderId }, { orderNumber: orderId }, { shopifyOrderId: orderId }] },
      include: { shipments: { orderBy: { createdAt: 'desc' }, take: 1 } }
    });
    if (!order) throw new NotFoundException('Pedido no encontrado');
    const shipment = order.shipments[0];
    if (!shipment) throw new BadRequestException('Este pedido no tiene etiqueta para reimprimir.');
    return this.requestReprint(shipment.id);
  }

  async requestReprint(id: string) {
    const shipment = await this.prisma.shipment.findUnique({ where: { id }, include: { order: true } });
    if (!shipment) throw new NotFoundException('Envío no encontrado');
    if (!shipment.labelUrl) {
      if (shipment.provider === 'SENDCLOUD' && shipment.sendcloudParcelId) {
        const remote = await this.sendcloud.createLabel(shipment.sendcloudParcelId);
        if (remote.labelUrl) {
          await this.prisma.shipment.update({ where: { id }, data: { labelUrl: remote.labelUrl } });
          shipment.labelUrl = remote.labelUrl;
        } else if (Number(remote.statusId) === 1002 || /announcement failed/i.test(remote.statusMessage ?? '')) {
          await this.prisma.shipment.update({ where: { id }, data: { status: 'ERROR' } });
          await this.prisma.order.update({ where: { id: shipment.orderId }, data: { operationalStatus: 'READY_FOR_LABEL' } });
          throw new BadRequestException('Sendcloud rechazó la etiqueta anterior. El pedido está listo para generar una nueva.');
        }
      }
      if (!shipment.labelUrl) throw new BadRequestException('El PDF todavía no está disponible en Sendcloud.');
    }
    const deleted = await this.prisma.activityLog.deleteMany({
      where: { entityType: 'Shipment', entityId: id, action: 'LABEL_PRINTED' }
    });
    await this.prisma.shipment.update({ where: { id }, data: { status: 'LABEL_CREATED' } });
    await this.activity.log({
      entityType: 'Shipment',
      entityId: id,
      action: 'LABEL_REPRINT_REQUESTED',
      message: `Reimpresión solicitada para ${shipment.order.orderNumber}`
    });
    return { ok: true, shipmentId: id, removedPrintLogs: deleted.count };
  }

  async findFinalized() {
    const shipments = await this.prisma.shipment.findMany({
      where: { status: { in: ['IN_TRANSIT', 'DELIVERED'] } },
      include: {
        order: {
          select: {
            id: true, orderNumber: true, customerName: true, shippingMethod: true,
            packagePhoto: true, packagePhotoAt: true, preparedAt: true,
            items: { select: { id: true, sku: true, title: true, variantTitle: true, quantity: true, color: true, size: true, unitPrice: true, imageUrl: true } }
          }
        }
      },
      orderBy: { updatedAt: 'desc' },
      take: 200
    });
    return shipments.map((shipment) => ({
      id: shipment.id,
      orderId: shipment.orderId,
      orderNumber: shipment.order.orderNumber,
      customer: shipment.order.customerName,
      shippingMethod: shipment.order.shippingMethod,
      trackingNumber: shipment.trackingNumber,
      trackingUrl: shipment.trackingUrl,
      carrier: shipment.carrier,
      status: shipment.status,
      trackingStatus: shipment.trackingStatus,
      hasPhoto: Boolean(shipment.packagePhoto),
      hasOrderPhoto: Boolean(shipment.order.packagePhoto),
      packagePhotoAt: shipment.packagePhotoAt ?? shipment.order.packagePhotoAt ?? null,
      preparedAt: shipment.order.preparedAt ?? null,
      finalizedAt: shipment.updatedAt,
      cost: shipment.cost,
      createdAt: shipment.createdAt,
      updatedAt: shipment.updatedAt,
      items: shipment.order.items
    }));
  }

  async finalizedDailySummary(days = 60) {
    const safeDays = Number.isFinite(days) ? Math.min(Math.max(Math.trunc(days), 1), 365) : 60;
    const since = new Date();
    since.setUTCHours(0, 0, 0, 0);
    since.setUTCDate(since.getUTCDate() - safeDays - 1);

    const shipments = await this.prisma.shipment.findMany({
      where: {
        status: { in: ['IN_TRANSIT', 'DELIVERED'] },
        updatedAt: { gte: since }
      },
      select: { id: true, updatedAt: true }
    });

    const formatter = new Intl.DateTimeFormat('sv-SE', {
      timeZone: 'Europe/Madrid',
      year: 'numeric',
      month: '2-digit',
      day: '2-digit'
    });
    const counts = new Map<string, number>();
    for (const shipment of shipments) {
      const day = formatter.format(shipment.updatedAt);
      counts.set(day, (counts.get(day) ?? 0) + 1);
    }

    return {
      timezone: 'Europe/Madrid',
      total: shipments.length,
      days: Array.from(counts.entries())
        .map(([date, count]) => ({ date, count }))
        .sort((a, b) => b.date.localeCompare(a.date))
    };
  }

  async fetchTracking(id: string) {
    const shipment = await this.prisma.shipment.findUnique({
      where: { id },
      include: { order: true }
    });
    if (!shipment) throw new NotFoundException('Envio no encontrado');
    if (!shipment.sendcloudParcelId) {
      return {
        shipmentId: shipment.id,
        trackingNumber: shipment.trackingNumber,
        trackingUrl: shipment.trackingUrl,
        status: shipment.trackingStatus ?? shipment.status,
        carrier: shipment.carrier,
        events: [] as Array<{ status: string; message?: string; at?: string }>,
        cached: true
      };
    }
    try {
      const live = await this.sendcloud.getTracking(shipment.sendcloudParcelId);
      const events = Array.isArray((live as any).events) ? (live as any).events : (live as any).statusEvents ?? [];
      const status = (live as any).status?.message ?? (live as any).status ?? shipment.trackingStatus ?? shipment.status;
      await this.prisma.shipment.update({
        where: { id: shipment.id },
        data: {
          trackingStatus: typeof status === 'string' ? status : undefined,
          trackingUrl: (live as any).trackingUrl ?? shipment.trackingUrl,
          trackingNumber: (live as any).trackingNumber ?? shipment.trackingNumber,
          trackingSyncedAt: new Date()
        }
      });
      return {
        shipmentId: shipment.id,
        trackingNumber: (live as any).trackingNumber ?? shipment.trackingNumber,
        trackingUrl: (live as any).trackingUrl ?? shipment.trackingUrl,
        status,
        carrier: (live as any).carrier ?? shipment.carrier,
        events,
        cached: false
      };
    } catch (error) {
      return {
        shipmentId: shipment.id,
        trackingNumber: shipment.trackingNumber,
        trackingUrl: shipment.trackingUrl,
        status: shipment.trackingStatus ?? shipment.status,
        carrier: shipment.carrier,
        events: [],
        error: error instanceof Error ? error.message : String(error),
        cached: true
      };
    }
  }

  private decodePhoto(input?: string): Buffer | undefined {
    if (!input) return undefined;
    const stripped = input.replace(/^data:image\/[a-z]+;base64,/i, '');
    try {
      const buffer = Buffer.from(stripped, 'base64');
      if (buffer.length < 200) return undefined;
      return buffer;
    } catch {
      return undefined;
    }
  }

  private assertPrintAgentToken(token?: string) {
    const configured = this.config.get<string>('PRINT_AGENT_TOKEN')?.trim();
    if (!configured) return;
    if (token !== configured) throw new UnauthorizedException('Print agent token invalido');
  }
}
