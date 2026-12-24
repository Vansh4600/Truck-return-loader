/**
 * Mock Payment Provider — DEMO ONLY.
 *
 * Simulates a payment lifecycle in-memory without ever contacting a real
 * payment gateway. All records are flagged `isDemo: true`. Replace with a
 * real provider (Razorpay, Stripe, etc.) by implementing `PaymentProvider`.
 */

import type {
  CreatePaymentInput,
  PaymentProvider,
  PaymentRecord,
  PayoutInput,
  PayoutRecord,
  RefundPaymentInput,
  VerifyPaymentInput,
} from './provider';

function generateId(prefix: string): string {
  return `${prefix}_${Math.random().toString(36).slice(2, 10)}${Date.now().toString(36)}`;
}

function assertPositiveAmount(amount: number, label = 'Amount'): void {
  if (!Number.isFinite(amount) || amount <= 0) {
    throw new Error(`${label} must be a positive number.`);
  }
}

function assertCurrency(currency: string): void {
  if (typeof currency !== 'string' || !/^[A-Z]{3}$/.test(currency)) {
    throw new Error('Currency must be a 3-letter ISO code.');
  }
}

function assertNonEmpty(value: string, label: string): void {
  if (typeof value !== 'string' || value.trim().length === 0) {
    throw new Error(`${label} is required.`);
  }
}

export class MockPaymentProvider implements PaymentProvider {
  private readonly payments = new Map<string, PaymentRecord>();

  async createPayment(input: CreatePaymentInput): Promise<PaymentRecord> {
    assertNonEmpty(input.bookingId, 'bookingId');
    assertNonEmpty(input.payerId, 'payerId');
    assertNonEmpty(input.payeeId, 'payeeId');
    assertPositiveAmount(input.amount);
    assertCurrency(input.currency);

    const record: PaymentRecord = {
      id: generateId('demo_pay'),
      bookingId: input.bookingId,
      amount: input.amount,
      currency: input.currency,
      status: 'pending',
      provider: 'mock',
      providerReference: generateId('demo_ref'),
      isDemo: true,
      createdAt: new Date().toISOString(),
    };
    this.payments.set(record.id, record);
    return { ...record };
  }

  async verifyPayment(input: VerifyPaymentInput): Promise<PaymentRecord> {
    assertNonEmpty(input.paymentId, 'paymentId');
    const existing = this.payments.get(input.paymentId);
    if (!existing) {
      throw new Error('Unknown payment id.');
    }
    if (existing.status !== 'pending' && existing.status !== 'authorized') {
      throw new Error(`Payment cannot be verified from status "${existing.status}".`);
    }
    if (existing.providerReference && input.providerReference !== existing.providerReference) {
      throw new Error('Payment reference does not match.');
    }
    const updated: PaymentRecord = {
      ...existing,
      status: 'captured',
      providerReference: existing.providerReference ?? input.providerReference ?? null,
    };
    this.payments.set(updated.id, updated);
    return { ...updated };
  }

  async refundPayment(input: RefundPaymentInput): Promise<PaymentRecord> {
    assertNonEmpty(input.paymentId, 'paymentId');
    const existing = this.payments.get(input.paymentId);
    if (!existing) {
      throw new Error('Unknown payment id.');
    }
    if (existing.status !== 'captured') {
      throw new Error('Only captured payments can be refunded.');
    }
    const amount = input.amount ?? existing.amount;
    assertPositiveAmount(amount, 'Refund amount');
    if (amount > existing.amount) {
      throw new Error('Refund amount cannot exceed the original payment amount.');
    }
    const updated: PaymentRecord = {
      ...existing,
      amount,
      status: 'refunded',
      providerReference: generateId('demo_refund'),
    };
    this.payments.set(updated.id, updated);
    return { ...updated };
  }

  async payout(input: PayoutInput): Promise<PayoutRecord> {
    assertNonEmpty(input.truckOwnerId, 'truckOwnerId');
    assertNonEmpty(input.bookingId, 'bookingId');
    assertPositiveAmount(input.amount);
    assertCurrency(input.currency);
    return {
      id: generateId('demo_payout'),
      truckOwnerId: input.truckOwnerId,
      amount: input.amount,
      currency: input.currency,
      status: 'processed',
      isDemo: true,
    };
  }
}

export const mockPaymentProvider = new MockPaymentProvider();
