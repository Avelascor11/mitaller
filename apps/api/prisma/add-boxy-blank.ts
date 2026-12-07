import 'dotenv/config';
import { PrismaClient } from '@prisma/client';

const prisma = new PrismaClient();

const sizes = ['S', 'M', 'L', 'XL', 'XXL'];
async function main() {
  const shelf = await prisma.stockLocation.upsert({
    where: { code: 'EST-A-01' },
    update: { name: 'Estanteria A 01', type: 'SHELF' },
    create: { code: 'EST-A-01', name: 'Estanteria A 01', type: 'SHELF' }
  });

  for (const size of sizes) {
    const article = await prisma.supplierArticle.findFirstOrThrow({
      where: {
        supplier: 'FALK_ROSS', styleCode: { in: ['108.39', '10839', 'BY163'] },
        color: { equals: 'White', mode: 'insensitive' },
        size: { in: size === 'XXL' ? ['XXL', '2XL'] : [size] }
      }
    });
    const item = {
      sku: `BLANK-BOX-TS-WHT-${size}`,
      name: `Camiseta Blanca BOXY - ${size}`,
      color: 'Blanca',
      size,
      supplierSku: article.supplierSku
    };

    const stockItem = await prisma.stockItem.upsert({
      where: { sku: item.sku },
      update: {
        name: item.name,
        color: item.color,
        size: item.size,
        supplierSku: item.supplierSku,
        minStock: 0
      },
      create: {
        sku: item.sku,
        name: item.name,
        type: 'BLANK_GARMENT',
        color: item.color,
        size: item.size,
        supplierSku: item.supplierSku,
        minStock: 0
      }
    });

    await prisma.stockLevel.upsert({
      where: { stockItemId_locationId: { stockItemId: stockItem.id, locationId: shelf.id } },
      update: {},
      create: { stockItemId: stockItem.id, locationId: shelf.id, quantity: 0 }
    });

    await prisma.supplierArticle.update({
      where: { id: article.id }, data: { purchasePrice: '7.51' }
    });
  }

  console.log(`Camiseta Blanca BOXY añadida en ${sizes.length} tallas.`);
}

main()
  .catch((error) => {
    console.error(error);
    process.exitCode = 1;
  })
  .finally(async () => {
    await prisma.$disconnect();
  });
