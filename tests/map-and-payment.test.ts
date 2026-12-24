import { describe, expect, it } from 'vitest';
import { MockMapProvider } from '@/lib/maps/mock-provider';
import { getCity, findCorridor } from '@/lib/maps/cities';
import { MockPaymentProvider } from '@/lib/payments/mock-provider';
import { citySchema } from '@/lib/validation/schemas';

describe('MockMapProvider / city normalisation', () => {
  it('looks up cities case-insensitively', async () => {
    expect(getCity('delhi')?.name).toBe('Delhi');
    expect(getCity('  kAnPuR ')?.name).toBe('Kanpur');
    expect(findCorridor('delhi', 'kanpur')?.distanceKm).toBe(470);

    const provider = new MockMapProvider();
    const route = await provider.calculateRoute('delhi', 'kanpur');
    expect(route.distanceKm).toBe(470);
    expect(route.waypointCities[0]).toBe('Delhi');
  });

  it('rejects unknown cities instead of silently falling back to Delhi', async () => {
    const provider = new MockMapProvider();
    await expect(provider.calculateRoute('Atlantis', 'Kanpur')).rejects.toThrow(/unknown city/i);
    expect(getCity('Atlantis')).toBeUndefined();
    expect(citySchema.safeParse('Atlantis').success).toBe(false);
    expect(citySchema.safeParse('delhi').success).toBe(true);
  });
});

describe('MockPaymentProvider contract', () => {
  it('validates and preserves payment fields across verify/refund', async () => {
    const provider = new MockPaymentProvider();
    await expect(
      provider.createPayment({ bookingId: 'b1', amount: 0, currency: 'INR', payerId: 'p1', payeeId: 'p2' })
    ).rejects.toThrow(/positive/i);

    const created = await provider.createPayment({
      bookingId: 'booking-1',
      amount: 18500,
      currency: 'INR',
      payerId: 'shipper-1',
      payeeId: 'owner-1',
    });
    expect(created.status).toBe('pending');
    expect(created.isDemo).toBe(true);

    const verified = await provider.verifyPayment({
      paymentId: created.id,
      providerReference: created.providerReference!,
    });
    expect(verified.status).toBe('captured');
    expect(verified.bookingId).toBe('booking-1');
    expect(verified.amount).toBe(18500);
    expect(verified.currency).toBe('INR');

    await expect(
      provider.refundPayment({ paymentId: created.id, amount: 20000 })
    ).rejects.toThrow(/exceed/i);
    const refunded = await provider.refundPayment({ paymentId: created.id, amount: 5000 });
    expect(refunded.status).toBe('refunded');
    expect(refunded.bookingId).toBe('booking-1');
    expect(refunded.currency).toBe('INR');
    expect(refunded.amount).toBe(5000);
  });

  it('rejects unknown payments and invalid payouts', async () => {
    const provider = new MockPaymentProvider();
    await expect(
      provider.verifyPayment({ paymentId: 'missing', providerReference: 'ref' })
    ).rejects.toThrow(/unknown payment/i);
    await expect(
      provider.refundPayment({ paymentId: 'missing' })
    ).rejects.toThrow(/unknown payment/i);
    await expect(
      provider.payout({ truckOwnerId: 'owner-1', bookingId: 'b1', amount: -1, currency: 'INR' })
    ).rejects.toThrow(/positive/i);
    await expect(
      provider.payout({ truckOwnerId: 'owner-1', bookingId: 'b1', amount: 100, currency: 'rupees' })
    ).rejects.toThrow(/currency/i);
  });
});
