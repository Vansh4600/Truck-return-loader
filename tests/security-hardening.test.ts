import { describe, expect, it } from 'vitest';
import { readFileSync, existsSync } from 'node:fs';
import { resolve } from 'node:path';

const root = resolve(__dirname, '..');
const sql = readFileSync(resolve(root, 'supabase/migrations/0004_security_hardening.sql'), 'utf8');

describe('Security hardening migration', () => {
  it('never trusts admin role from signup metadata', () => {
    expect(sql).toMatch(/requested_role text := lower\(coalesce\(new\.raw_user_meta_data->>'role', 'shipper'\)\)/);
    expect(sql).toMatch(/safe_role := 'truck_owner'/);
    expect(sql).toMatch(/safe_role := 'shipper'/);
    expect(sql).not.toMatch(/\(new\.raw_user_meta_data->>'role'\)::user_role/);
  });

  it('blocks profile privilege/rating escalation and revoked sessions', () => {
    expect(sql).toMatch(/trg_profiles_privileges/);
    expect(sql).toMatch(/Privileged profile fields cannot be changed/);
    expect(sql).toMatch(/Rating fields cannot be edited directly/);
    expect(sql).toMatch(/delete from auth\.sessions/);
  });

  it('enforces booking, trip, rating, message, payment and verification integrity', () => {
    for (const trigger of [
      'trg_bookings_integrity',
      'trg_trips_integrity',
      'trg_ratings_integrity',
      'trg_messages_integrity',
      'trg_payments_integrity',
      'trg_trucks_integrity',
      'trg_truck_documents_integrity',
    ]) {
      expect(sql).toContain(trigger);
    }
    expect(sql).toMatch(/drop policy if exists "notifications_insert_system"/);
    expect(sql).toMatch(/drop policy if exists "payments_write_shipper_or_admin"/);
    expect(sql).toMatch(/drop constraint if exists uq_load_truck_active/);
    expect(sql).toMatch(/uq_bookings_active_load_truck/);
    expect(sql).toMatch(/security_invoker = true/);
    expect(sql).toMatch(/round\(t\.current_lat::numeric, 1\)/);
  });

  it('adds a dashboard route and renders auth errors', () => {
    expect(existsSync(resolve(root, 'app/dashboard/page.tsx'))).toBe(true);
    const login = readFileSync(resolve(root, 'app/(auth)/login/page.tsx'), 'utf8');
    const signup = readFileSync(resolve(root, 'app/(auth)/signup/page.tsx'), 'utf8');
    expect(login).toMatch(/searchParams\.error/);
    expect(login).toMatch(/searchParams\.notice/);
    expect(signup).toMatch(/searchParams\.error/);
    expect(login).not.toMatch(/Demo@12345/);
  });
});
