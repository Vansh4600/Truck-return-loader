-- ============================================================================
-- BackHaul security hardening migration (0004)
--
-- Enforces the boundaries that previously lived only in client/app code:
--   * never trust signup metadata for admin role
--   * prevent profile privilege/verification/rating self-escalation
--   * enforce booking/trip state machines, actor and price integrity in DB
--   * restrict notifications, payments, ratings, messages, verification fields
--   * block suspended/banned accounts from RLS-protected data
--   * harden discovery views (security_invoker + city-level coordinates)
--   * replace unconditional booking uniqueness with partial active indexes
-- ============================================================================

-- ---------------------------------------------------------------------------
-- Helpers (fixed search_path, active-account check)
-- ---------------------------------------------------------------------------
create or replace function public.is_admin()
returns boolean as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = 'admin' and account_status = 'active'
  );
$$ language sql security definer stable set search_path = public, pg_temp;

create or replace function public.current_role_is(target_role user_role)
returns boolean as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and role = target_role and account_status = 'active'
  );
$$ language sql security definer stable set search_path = public, pg_temp;

create or replace function public.is_active_account()
returns boolean as $$
  select exists (
    select 1 from public.profiles
    where id = auth.uid() and account_status = 'active'
  );
$$ language sql security definer stable set search_path = public, pg_temp;

-- ---------------------------------------------------------------------------
-- handle_new_user: allowlist only shipper/truck_owner from metadata
-- ---------------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger as $$
declare
  requested_role text := lower(coalesce(new.raw_user_meta_data->>'role', 'shipper'));
  safe_role public.user_role;
  safe_name text;
begin
  if requested_role = 'truck_owner' then
    safe_role := 'truck_owner';
  else
    safe_role := 'shipper';
  end if;

  safe_name := trim(coalesce(new.raw_user_meta_data->>'full_name', ''));
  if char_length(safe_name) < 2 then
    safe_name := 'New User';
  end if;

  insert into public.profiles (
    id, role, full_name, email, phone, company_name,
    verification_status, account_status, rating_avg, rating_count
  )
  values (
    new.id,
    safe_role,
    left(safe_name, 100),
    coalesce(new.email, ''),
    nullif(new.raw_user_meta_data->>'phone', ''),
    nullif(new.raw_user_meta_data->>'company_name', ''),
    'pending',
    'active',
    0,
    0
  )
  on conflict (id) do nothing;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function public.handle_new_user();

-- ---------------------------------------------------------------------------
-- Profile privilege guard + rating refresh + session revocation
-- ---------------------------------------------------------------------------
create or replace function public.enforce_profile_privileges()
returns trigger as $$
declare
  actor uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    if actor is not null and not public.is_admin() then
      if new.id <> actor then
        raise exception 'Cannot create a profile for another user';
      end if;
      if new.role not in ('shipper', 'truck_owner') then
        raise exception 'Role cannot be self-assigned';
      end if;
      new.account_status := 'active';
      new.verification_status := 'pending';
      new.rating_avg := 0;
      new.rating_count := 0;
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE' then
    if actor is not null and not public.is_admin() then
      if new.id is distinct from old.id or new.created_at is distinct from old.created_at then
        raise exception 'Profile identity fields are immutable';
      end if;
      if new.role is distinct from old.role
         or new.account_status is distinct from old.account_status
         or new.verification_status is distinct from old.verification_status
         or new.email is distinct from old.email then
        raise exception 'Privileged profile fields cannot be changed by users';
      end if;
    end if;
    -- Rating aggregates are maintained only by the rating trigger/service role.
    if actor is not null
       and (new.rating_avg is distinct from old.rating_avg
            or new.rating_count is distinct from old.rating_count)
       and coalesce(current_setting('app.rating_refresh', true), '') <> 'on' then
      raise exception 'Rating fields cannot be edited directly';
    end if;
    return new;
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_profiles_privileges on profiles;
create trigger trg_profiles_privileges
  before insert or update on profiles
  for each row execute function public.enforce_profile_privileges();

create or replace function public.refresh_profile_rating()
returns trigger as $$
begin
  perform set_config('app.rating_refresh', 'on', true);
  update public.profiles
  set
    rating_count = (select count(*) from public.ratings where ratee_id = new.ratee_id),
    rating_avg = (select coalesce(avg(stars), 0) from public.ratings where ratee_id = new.ratee_id)
  where id = new.ratee_id;
  perform set_config('app.rating_refresh', 'off', true);
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists on_rating_created on ratings;
create trigger on_rating_created
  after insert on ratings
  for each row execute function public.refresh_profile_rating();

create or replace function public.revoke_sessions_on_account_status()
returns trigger as $$
begin
  if new.account_status in ('suspended', 'banned')
     and new.account_status is distinct from old.account_status then
    delete from auth.sessions where user_id = new.id;
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, auth, pg_temp;

drop trigger if exists trg_profiles_revoke_sessions on profiles;
create trigger trg_profiles_revoke_sessions
  after update of account_status on profiles
  for each row execute function public.revoke_sessions_on_account_status();

-- ---------------------------------------------------------------------------
-- Verification-field guards (trucks + truck_documents)
-- ---------------------------------------------------------------------------
create or replace function public.enforce_truck_integrity()
returns trigger as $$
declare actor uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    if actor is not null and not public.is_admin() then
      new.verification_status := 'pending';
    end if;
    return new;
  end if;
  if tg_op = 'UPDATE' then
    if actor is not null and not public.is_admin() then
      if new.owner_id is distinct from old.owner_id
         or new.verification_status is distinct from old.verification_status
         or new.created_at is distinct from old.created_at then
        raise exception 'Truck ownership and verification fields cannot be changed by owner';
      end if;
    end if;
    return new;
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_trucks_integrity on trucks;
create trigger trg_trucks_integrity
  before insert or update on trucks
  for each row execute function public.enforce_truck_integrity();

create or replace function public.enforce_truck_document_integrity()
returns trigger as $$
declare actor uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    if actor is not null and not public.is_admin() then
      new.verification_status := 'pending';
    end if;
    return new;
  end if;
  if tg_op = 'UPDATE' then
    if actor is not null and not public.is_admin() then
      if new.verification_status is distinct from old.verification_status
         or new.truck_id is distinct from old.truck_id then
        raise exception 'Document verification can only be changed by an admin';
      end if;
    end if;
    return new;
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_truck_documents_integrity on truck_documents;
create trigger trg_truck_documents_integrity
  before insert or update on truck_documents
  for each row execute function public.enforce_truck_document_integrity();

-- ---------------------------------------------------------------------------
-- Booking integrity + state machine
-- ---------------------------------------------------------------------------
create or replace function public.booking_transition_allowed(
  p_from booking_status,
  p_to booking_status,
  p_actor text
) returns boolean as $$
  select case
    when p_from::text = 'requested'
      and p_to::text in ('accepted', 'rejected', 'cancelled')
      and p_actor in ('truck_owner', 'shipper', 'admin', 'system') then true
    when p_from::text = 'accepted'
      and p_to::text in ('confirmed', 'cancelled', 'disputed')
      and p_actor in ('shipper', 'truck_owner', 'admin', 'system') then true
    when p_from::text = 'confirmed'
      and p_to::text in ('pickup', 'cancelled', 'disputed')
      and p_actor in ('truck_owner', 'admin', 'system') then true
    when p_from::text = 'pickup'
      and p_to::text in ('in_transit', 'disputed')
      and p_actor in ('truck_owner', 'admin', 'system') then true
    when p_from::text = 'in_transit'
      and p_to::text in ('delivered', 'disputed')
      and p_actor in ('truck_owner', 'admin', 'system') then true
    when p_from::text = 'delivered'
      and p_to::text in ('completed', 'disputed')
      and p_actor in ('shipper', 'admin', 'system') then true
    when p_from::text = 'disputed'
      and p_to::text in ('completed', 'cancelled')
      and p_actor in ('admin', 'system') then true
    else false
  end;
$$ language sql immutable;

create or replace function public.enforce_booking_integrity()
returns trigger as $$
declare
  actor uuid := auth.uid();
  actor_role text;
  load_row public.loads%rowtype;
  truck_row public.trucks%rowtype;
begin
  if tg_op = 'INSERT' then
    select * into load_row from public.loads where id = new.load_id;
    if not found then raise exception 'Load does not exist'; end if;
    select * into truck_row from public.trucks where id = new.truck_id;
    if not found then raise exception 'Truck does not exist'; end if;

    if new.shipper_id is distinct from load_row.shipper_id then
      raise exception 'Booking shipper must match the load shipper';
    end if;
    if new.truck_owner_id is distinct from truck_row.owner_id then
      raise exception 'Booking truck owner must match the truck owner';
    end if;
    if new.shipper_id = new.truck_owner_id then
      raise exception 'Cannot book your own load';
    end if;
    if load_row.status not in ('posted', 'matched') then
      raise exception 'Load is not open for booking';
    end if;

    -- Server-derived fields: never trust client-supplied status/price.
    new.status := 'requested';
    new.agreed_price := load_row.offered_price;
    new.requested_at := now();
    new.responded_at := null;
    new.confirmed_at := null;
    return new;
  end if;

  if tg_op = 'UPDATE' then
    if actor is null then
      return new; -- service_role / server-side maintenance
    end if;

    if new.load_id is distinct from old.load_id
       or new.truck_id is distinct from old.truck_id
       or new.shipper_id is distinct from old.shipper_id
       or new.truck_owner_id is distinct from old.truck_owner_id
       or new.created_at is distinct from old.created_at
       or new.requested_at is distinct from old.requested_at then
      raise exception 'Booking relationship fields are immutable';
    end if;

    if not public.is_admin() then
      if new.agreed_price is distinct from old.agreed_price then
        raise exception 'Agreed price cannot be changed by participants';
      end if;
      if new.match_score is distinct from old.match_score then
        raise exception 'Match score cannot be changed by participants';
      end if;
    end if;

    if public.is_admin() then
      actor_role := 'admin';
    elsif actor = old.truck_owner_id then
      actor_role := 'truck_owner';
    elsif actor = old.shipper_id then
      actor_role := 'shipper';
    else
      raise exception 'Not a participant in this booking';
    end if;

    if new.status is distinct from old.status then
      if not public.booking_transition_allowed(old.status, new.status, actor_role) then
        raise exception 'Invalid booking status transition from % to % by %', old.status, new.status, actor_role;
      end if;
      if new.status in ('accepted', 'rejected') then
        new.responded_at := coalesce(new.responded_at, now());
      elsif new.status = 'confirmed' then
        new.confirmed_at := coalesce(new.confirmed_at, now());
      end if;
    end if;
    return new;
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_bookings_integrity on bookings;
create trigger trg_bookings_integrity
  before insert or update on bookings
  for each row execute function public.enforce_booking_integrity();

-- Replace unconditional unique(load_id, truck_id) with partial active indexes.
alter table bookings drop constraint if exists uq_load_truck_active;
create unique index if not exists uq_bookings_active_load_truck
  on bookings(load_id, truck_id)
  where status in ('requested', 'accepted', 'confirmed', 'pickup', 'in_transit', 'delivered', 'disputed');
create unique index if not exists uq_bookings_active_load
  on bookings(load_id)
  where status in ('confirmed', 'pickup', 'in_transit', 'delivered');
create unique index if not exists uq_bookings_active_truck
  on bookings(truck_id)
  where status in ('confirmed', 'pickup', 'in_transit', 'delivered');

-- ---------------------------------------------------------------------------
-- Rating integrity: ratee must be the booking counterparty, never self
-- ---------------------------------------------------------------------------
create or replace function public.enforce_rating_integrity()
returns trigger as $$
declare
  actor uuid := auth.uid();
  booking_row public.bookings%rowtype;
  expected_ratee uuid;
begin
  if tg_op = 'UPDATE' then
    if actor is not null then
      raise exception 'Ratings are immutable';
    end if;
    return new;
  end if;

  if actor is not null and new.rater_id <> actor then
    raise exception 'Cannot rate as another user';
  end if;
  select * into booking_row from public.bookings where id = new.booking_id;
  if not found or booking_row.status <> 'completed' then
    raise exception 'Ratings require a completed booking';
  end if;
  if new.rater_id = booking_row.shipper_id then
    expected_ratee := booking_row.truck_owner_id;
  elsif new.rater_id = booking_row.truck_owner_id then
    expected_ratee := booking_row.shipper_id;
  else
    raise exception 'Rater is not a booking participant';
  end if;
  if new.ratee_id <> expected_ratee or new.ratee_id = new.rater_id then
    raise exception 'Rating target must be the booking counterparty';
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_ratings_integrity on ratings;
create trigger trg_ratings_integrity
  before insert or update on ratings
  for each row execute function public.enforce_rating_integrity();

-- ---------------------------------------------------------------------------
-- Message integrity: recipient must be the booking counterparty
-- ---------------------------------------------------------------------------
create or replace function public.enforce_message_integrity()
returns trigger as $$
declare
  actor uuid := auth.uid();
  booking_row public.bookings%rowtype;
  expected_recipient uuid;
begin
  if actor is not null and new.sender_id <> actor then
    raise exception 'Cannot send a message as another user';
  end if;
  select * into booking_row from public.bookings where id = new.booking_id;
  if not found or booking_row.status in ('rejected', 'cancelled') then
    raise exception 'Messaging is not available for this booking';
  end if;
  if new.sender_id = booking_row.shipper_id then
    expected_recipient := booking_row.truck_owner_id;
  elsif new.sender_id = booking_row.truck_owner_id then
    expected_recipient := booking_row.shipper_id;
  else
    raise exception 'Sender is not a booking participant';
  end if;
  if new.recipient_id <> expected_recipient or new.recipient_id = new.sender_id then
    raise exception 'Message recipient must be the booking counterparty';
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_messages_integrity on messages;
create trigger trg_messages_integrity
  before insert on messages
  for each row execute function public.enforce_message_integrity();

-- ---------------------------------------------------------------------------
-- Payment integrity: server-derived amount/status/provider only
-- ---------------------------------------------------------------------------
create or replace function public.enforce_payment_integrity()
returns trigger as $$
declare
  actor uuid := auth.uid();
  expected_amount numeric(12,2);
begin
  if tg_op = 'UPDATE' then
    if actor is not null then
      raise exception 'Payments can only be updated by the server';
    end if;
    return new;
  end if;

  select coalesce(b.agreed_price, l.offered_price)
    into expected_amount
  from public.bookings b
  join public.loads l on l.id = b.load_id
  where b.id = new.booking_id;
  if expected_amount is null then
    raise exception 'Payment booking does not exist';
  end if;
  if new.amount <> expected_amount then
    raise exception 'Payment amount must match the booking amount';
  end if;
  if actor is not null then
    if new.status <> 'pending' or new.provider <> 'mock' or new.is_demo is not true or new.currency <> 'INR' then
      raise exception 'Payment status/provider are server-controlled';
    end if;
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_payments_integrity on payments;
create trigger trg_payments_integrity
  before insert or update on payments
  for each row execute function public.enforce_payment_integrity();

-- ---------------------------------------------------------------------------
-- Trip integrity + state machine + no participant deletes
-- ---------------------------------------------------------------------------
create or replace function public.trip_transition_allowed(
  p_from trip_status,
  p_to trip_status
) returns boolean as $$
  select case
    when p_from::text = 'scheduled' and p_to::text in ('pickup_pending', 'cancelled') then true
    when p_from::text = 'pickup_pending' and p_to::text in ('picked_up', 'cancelled') then true
    when p_from::text = 'picked_up' and p_to::text in ('in_transit', 'cancelled') then true
    when p_from::text = 'in_transit' and p_to::text in ('delivered') then true
    when p_from::text = 'delivered' and p_to::text in ('completed') then true
    else false
  end;
$$ language sql immutable;

create or replace function public.enforce_trip_integrity()
returns trigger as $$
declare actor uuid := auth.uid();
begin
  if tg_op = 'INSERT' then
    if actor is not null and not public.is_admin() then
      new.status := 'scheduled';
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE' then
    if actor is not null and not public.is_admin() then
      if new.booking_id is distinct from old.booking_id
         or new.created_at is distinct from old.created_at then
        raise exception 'Trip booking relationship is immutable';
      end if;
      if new.status is distinct from old.status
         and not public.trip_transition_allowed(old.status, new.status) then
        raise exception 'Invalid trip status transition from % to %', old.status, new.status;
      end if;
      if new.status = 'picked_up' and new.pickup_actual_at is null then
        new.pickup_actual_at := now();
      end if;
      if new.status = 'delivered' and new.delivery_actual_at is null then
        new.delivery_actual_at := now();
      end if;
    end if;
    return new;
  end if;

  if tg_op = 'DELETE' then
    if actor is not null and not public.is_admin() then
      raise exception 'Trips cannot be deleted by participants';
    end if;
    return old;
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_trips_integrity on trips;
create trigger trg_trips_integrity
  before insert or update or delete on trips
  for each row execute function public.enforce_trip_integrity();

-- ---------------------------------------------------------------------------
-- Notification update guard (read_at only for owners)
-- ---------------------------------------------------------------------------
create or replace function public.enforce_notification_update()
returns trigger as $$
declare actor uuid := auth.uid();
begin
  if actor is not null
     and (new.user_id is distinct from old.user_id
          or new.type is distinct from old.type
          or new.title is distinct from old.title
          or new.body is distinct from old.body
          or new.metadata is distinct from old.metadata
          or new.created_at is distinct from old.created_at) then
    raise exception 'Notifications are read-only except for read_at';
  end if;
  return new;
end;
$$ language plpgsql security definer set search_path = public, pg_temp;

drop trigger if exists trg_notifications_update on notifications;
create trigger trg_notifications_update
  before update on notifications
  for each row execute function public.enforce_notification_update();

-- ---------------------------------------------------------------------------
-- RLS policy refresh (active account everywhere + tightened writes)
-- ---------------------------------------------------------------------------
alter table profiles enable row level security;

drop policy if exists "profiles_select_own_or_admin" on profiles;
create policy "profiles_select_own_or_admin"
  on profiles for select
  using (is_admin() or (is_active_account() and id = auth.uid()));

drop policy if exists "profiles_select_booking_counterparty" on profiles;
create policy "profiles_select_booking_counterparty"
  on profiles for select
  using (
    is_active_account() and exists (
      select 1 from bookings b
      where b.status not in ('rejected', 'cancelled')
        and ((b.shipper_id = auth.uid() and b.truck_owner_id = profiles.id)
          or (b.truck_owner_id = auth.uid() and b.shipper_id = profiles.id))
    )
  );

drop policy if exists "profiles_insert_self" on profiles;
create policy "profiles_insert_self"
  on profiles for insert
  with check (
    id = auth.uid()
    and role in ('shipper', 'truck_owner')
    and account_status = 'active'
    and verification_status = 'pending'
    and rating_avg = 0
    and rating_count = 0
  );

drop policy if exists "profiles_update_own_or_admin" on profiles;
create policy "profiles_update_own_or_admin"
  on profiles for update
  using (is_admin() or (is_active_account() and id = auth.uid()))
  with check (is_admin() or (is_active_account() and id = auth.uid()));

-- trucks
drop policy if exists "trucks_select_own_or_admin" on trucks;
create policy "trucks_select_own_or_admin"
  on trucks for select
  using (is_admin() or (is_active_account() and owner_id = auth.uid()));

drop policy if exists "trucks_select_booking_participant" on trucks;
create policy "trucks_select_booking_participant"
  on trucks for select
  using (
    is_active_account() and exists (
      select 1 from bookings b
      where b.truck_id = trucks.id
        and b.status not in ('rejected', 'cancelled')
        and (b.truck_owner_id = auth.uid() or b.shipper_id = auth.uid())
    )
  );

drop policy if exists "trucks_insert_owner" on trucks;
create policy "trucks_insert_owner"
  on trucks for insert
  with check (is_active_account() and owner_id = auth.uid() and current_role_is('truck_owner'));

drop policy if exists "trucks_update_own_or_admin" on trucks;
create policy "trucks_update_own_or_admin"
  on trucks for update
  using (is_admin() or (is_active_account() and owner_id = auth.uid()))
  with check (is_admin() or (is_active_account() and owner_id = auth.uid()));

drop policy if exists "trucks_delete_own_or_admin" on trucks;
create policy "trucks_delete_own_or_admin"
  on trucks for delete
  using (is_admin() or (is_active_account() and owner_id = auth.uid()));

-- truck_documents (split FOR ALL)
drop policy if exists "truck_documents_owner_or_admin" on truck_documents;
drop policy if exists "truck_documents_select_owner" on truck_documents;
create policy "truck_documents_select_owner"
  on truck_documents for select
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from trucks t where t.id = truck_documents.truck_id and t.owner_id = auth.uid()
    ))
  );
drop policy if exists "truck_documents_insert_owner" on truck_documents;
create policy "truck_documents_insert_owner"
  on truck_documents for insert
  with check (
    is_active_account() and exists (
      select 1 from trucks t where t.id = truck_documents.truck_id and t.owner_id = auth.uid()
    )
  );
drop policy if exists "truck_documents_update_owner" on truck_documents;
create policy "truck_documents_update_owner"
  on truck_documents for update
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from trucks t where t.id = truck_documents.truck_id and t.owner_id = auth.uid()
    ))
  )
  with check (
    is_admin() or (is_active_account() and exists (
      select 1 from trucks t where t.id = truck_documents.truck_id and t.owner_id = auth.uid()
    ))
  );
drop policy if exists "truck_documents_delete_owner" on truck_documents;
create policy "truck_documents_delete_owner"
  on truck_documents for delete
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from trucks t where t.id = truck_documents.truck_id and t.owner_id = auth.uid()
    ))
  );

-- truck_locations
drop policy if exists "truck_locations_owner_write" on truck_locations;
create policy "truck_locations_owner_write"
  on truck_locations for insert
  with check (
    is_active_account() and exists (
      select 1 from trucks t where t.id = truck_locations.truck_id and t.owner_id = auth.uid()
    )
  );
drop policy if exists "truck_locations_read_owner_or_counterparty_or_admin" on truck_locations;
create policy "truck_locations_read_owner_or_counterparty_or_admin"
  on truck_locations for select
  using (
    is_admin()
    or (is_active_account() and exists (
      select 1 from trucks t where t.id = truck_locations.truck_id and t.owner_id = auth.uid()
    ))
    or (is_active_account() and exists (
      select 1 from bookings b
      where b.truck_id = truck_locations.truck_id
        and b.shipper_id = auth.uid()
        and b.status in ('confirmed','pickup','in_transit','delivered','completed')
    ))
  );

-- loads: shipper/admin OR booked truck owner participant
drop policy if exists "loads_select_own_or_admin" on loads;
drop policy if exists "loads_select_participant_or_admin" on loads;
create policy "loads_select_participant_or_admin"
  on loads for select
  using (
    is_admin() or (is_active_account() and (
      shipper_id = auth.uid()
      or exists (
        select 1 from bookings b
        where b.load_id = loads.id
          and b.truck_owner_id = auth.uid()
          and b.status not in ('rejected', 'cancelled')
      )
    ))
  );
drop policy if exists "loads_insert_shipper" on loads;
create policy "loads_insert_shipper"
  on loads for insert
  with check (is_active_account() and shipper_id = auth.uid() and current_role_is('shipper'));
drop policy if exists "loads_update_own_or_admin" on loads;
create policy "loads_update_own_or_admin"
  on loads for update
  using (is_admin() or (is_active_account() and shipper_id = auth.uid()))
  with check (is_admin() or (is_active_account() and shipper_id = auth.uid()));
drop policy if exists "loads_delete_own_or_admin" on loads;
create policy "loads_delete_own_or_admin"
  on loads for delete
  using (is_admin() or (is_active_account() and shipper_id = auth.uid()));

-- load_items: split reads/writes so booked truck owners can read items
drop policy if exists "load_items_owner_or_admin" on load_items;
drop policy if exists "load_items_select_participant_or_admin" on load_items;
create policy "load_items_select_participant_or_admin"
  on load_items for select
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from loads l
      where l.id = load_items.load_id
        and (
          l.shipper_id = auth.uid()
          or exists (
            select 1 from bookings b
            where b.load_id = l.id
              and b.truck_owner_id = auth.uid()
              and b.status not in ('rejected', 'cancelled')
          )
        )
    ))
  );
drop policy if exists "load_items_insert_owner_or_admin" on load_items;
create policy "load_items_insert_owner_or_admin"
  on load_items for insert
  with check (
    is_admin() or (is_active_account() and exists (
      select 1 from loads l where l.id = load_items.load_id and l.shipper_id = auth.uid()
    ))
  );
drop policy if exists "load_items_update_owner_or_admin" on load_items;
create policy "load_items_update_owner_or_admin"
  on load_items for update
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from loads l where l.id = load_items.load_id and l.shipper_id = auth.uid()
    ))
  )
  with check (
    is_admin() or (is_active_account() and exists (
      select 1 from loads l where l.id = load_items.load_id and l.shipper_id = auth.uid()
    ))
  );
drop policy if exists "load_items_delete_owner_or_admin" on load_items;
create policy "load_items_delete_owner_or_admin"
  on load_items for delete
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from loads l where l.id = load_items.load_id and l.shipper_id = auth.uid()
    ))
  );

-- bookings
drop policy if exists "bookings_select_participant_or_admin" on bookings;
create policy "bookings_select_participant_or_admin"
  on bookings for select
  using (is_admin() or (is_active_account() and (shipper_id = auth.uid() or truck_owner_id = auth.uid())));

drop policy if exists "bookings_insert_truck_owner" on bookings;
create policy "bookings_insert_truck_owner"
  on bookings for insert
  with check (
    is_active_account()
    and current_role_is('truck_owner')
    and truck_owner_id = auth.uid()
    and shipper_id <> truck_owner_id
    and exists (
      select 1 from trucks t
      where t.id = truck_id and t.owner_id = auth.uid()
    )
    and exists (
      select 1 from loads l
      where l.id = load_id
        and l.shipper_id = bookings.shipper_id
        and l.status in ('posted', 'matched')
    )
  );

drop policy if exists "bookings_update_participant_or_admin" on bookings;
create policy "bookings_update_participant_or_admin"
  on bookings for update
  using (is_admin() or (is_active_account() and (shipper_id = auth.uid() or truck_owner_id = auth.uid())))
  with check (is_admin() or (is_active_account() and (shipper_id = auth.uid() or truck_owner_id = auth.uid())));

-- trips
drop policy if exists "trips_select_participant_or_admin" on trips;
create policy "trips_select_participant_or_admin"
  on trips for select
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from bookings b
      where b.id = booking_id and (b.shipper_id = auth.uid() or b.truck_owner_id = auth.uid())
    ))
  );
drop policy if exists "trips_write_truck_owner_or_admin" on trips;
drop policy if exists "trips_insert_truck_owner" on trips;
create policy "trips_insert_truck_owner"
  on trips for insert
  with check (
    is_active_account() and exists (
      select 1 from bookings b
      where b.id = booking_id and b.truck_owner_id = auth.uid()
    )
  );
drop policy if exists "trips_update_truck_owner_or_admin" on trips;
create policy "trips_update_truck_owner_or_admin"
  on trips for update
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from bookings b
      where b.id = booking_id and b.truck_owner_id = auth.uid()
    ))
  )
  with check (
    is_admin() or (is_active_account() and exists (
      select 1 from bookings b
      where b.id = booking_id and b.truck_owner_id = auth.uid()
    ))
  );
drop policy if exists "trips_delete_admin_only" on trips;
create policy "trips_delete_admin_only"
  on trips for delete
  using (is_admin());

-- payments: clients may read, writes are server/service-role only
drop policy if exists "payments_select_participant_or_admin" on payments;
create policy "payments_select_participant_or_admin"
  on payments for select
  using (
    is_admin() or (is_active_account() and exists (
      select 1 from bookings b
      where b.id = booking_id and (b.shipper_id = auth.uid() or b.truck_owner_id = auth.uid())
    ))
  );
drop policy if exists "payments_write_shipper_or_admin" on payments;

-- ratings
drop policy if exists "ratings_select_participant_or_admin" on ratings;
create policy "ratings_select_participant_or_admin"
  on ratings for select
  using (is_admin() or (is_active_account() and (rater_id = auth.uid() or ratee_id = auth.uid())));

drop policy if exists "ratings_insert_participant" on ratings;
create policy "ratings_insert_participant"
  on ratings for insert
  with check (
    is_active_account()
    and rater_id = auth.uid()
    and ratee_id <> rater_id
    and exists (
      select 1 from bookings b
      where b.id = booking_id
        and b.status = 'completed'
        and (
          (b.shipper_id = auth.uid() and b.truck_owner_id = ratings.ratee_id)
          or (b.truck_owner_id = auth.uid() and b.shipper_id = ratings.ratee_id)
        )
    )
  );

-- notifications: no client inserts (service role/RPC only)
drop policy if exists "notifications_insert_system" on notifications;
drop policy if exists "notifications_select_own" on notifications;
create policy "notifications_select_own"
  on notifications for select
  using (is_admin() or (is_active_account() and user_id = auth.uid()));
drop policy if exists "notifications_update_own" on notifications;
create policy "notifications_update_own"
  on notifications for update
  using (is_active_account() and user_id = auth.uid())
  with check (is_active_account() and user_id = auth.uid());

-- messages
drop policy if exists "messages_select_participant_or_admin" on messages;
create policy "messages_select_participant_or_admin"
  on messages for select
  using (is_admin() or (is_active_account() and (sender_id = auth.uid() or recipient_id = auth.uid())));

drop policy if exists "messages_insert_participant_after_booking" on messages;
create policy "messages_insert_participant_after_booking"
  on messages for insert
  with check (
    is_active_account()
    and sender_id = auth.uid()
    and recipient_id <> sender_id
    and exists (
      select 1 from bookings b
      where b.id = booking_id
        and b.status not in ('rejected', 'cancelled')
        and (
          (b.shipper_id = auth.uid() and b.truck_owner_id = messages.recipient_id)
          or (b.truck_owner_id = auth.uid() and b.shipper_id = messages.recipient_id)
        )
    )
  );

-- disputes
drop policy if exists "disputes_select_participant_or_admin" on disputes;
create policy "disputes_select_participant_or_admin"
  on disputes for select
  using (
    is_admin() or (is_active_account() and (
      raised_by = auth.uid() or exists (
        select 1 from bookings b
        where b.id = booking_id and (b.shipper_id = auth.uid() or b.truck_owner_id = auth.uid())
      )
    ))
  );
drop policy if exists "disputes_insert_participant" on disputes;
create policy "disputes_insert_participant"
  on disputes for insert
  with check (
    is_active_account() and raised_by = auth.uid() and exists (
      select 1 from bookings b
      where b.id = booking_id and (b.shipper_id = auth.uid() or b.truck_owner_id = auth.uid())
    )
  );
drop policy if exists "disputes_update_admin_only" on disputes;
create policy "disputes_update_admin_only"
  on disputes for update
  using (is_admin())
  with check (is_admin());

-- matching_results
drop policy if exists "matching_results_select_related_or_admin" on matching_results;
create policy "matching_results_select_related_or_admin"
  on matching_results for select
  using (
    is_admin() or (is_active_account() and (
      exists (select 1 from loads l where l.id = load_id and l.shipper_id = auth.uid())
      or exists (select 1 from trucks t where t.id = truck_id and t.owner_id = auth.uid())
    ))
  );
drop policy if exists "matching_results_write_service" on matching_results;
create policy "matching_results_write_service"
  on matching_results for insert
  with check (
    is_active_account() and (
      exists (select 1 from loads l where l.id = load_id and l.shipper_id = auth.uid())
      or exists (select 1 from trucks t where t.id = truck_id and t.owner_id = auth.uid())
      or is_admin()
    )
  );

-- ---------------------------------------------------------------------------
-- Discovery views: security_invoker + city-level (fuzzed) coordinates
-- ---------------------------------------------------------------------------
drop view if exists public_available_trucks;
create view public_available_trucks
with (security_invoker = true) as
select
  t.id,
  t.vehicle_type,
  t.capacity_tons,
  t.origin_city,
  t.destination_city,
  t.route_waypoints,
  round(t.current_lat::numeric, 1)::double precision as current_lat,
  round(t.current_lng::numeric, 1)::double precision as current_lng,
  t.available_from,
  t.available_to,
  t.min_price,
  t.status,
  t.verification_status,
  p.full_name as owner_name,
  p.rating_avg as owner_rating,
  p.rating_count as owner_rating_count
from trucks t
join profiles p on p.id = t.owner_id
where t.status = 'available'
  and p.account_status = 'active'
  and p.role = 'truck_owner';

comment on view public_available_trucks is
  'Non-sensitive truck fields exposed for cross-user discovery. Excludes owner_id, driver phone, vehicle number, exact address and exact coordinates (rounded to ~city level).';

drop view if exists public_open_loads;
create view public_open_loads
with (security_invoker = true) as
select
  l.id,
  l.pickup_city,
  l.destination_city,
  round(l.pickup_lat::numeric, 1)::double precision as pickup_lat,
  round(l.pickup_lng::numeric, 1)::double precision as pickup_lng,
  round(l.destination_lat::numeric, 1)::double precision as destination_lat,
  round(l.destination_lng::numeric, 1)::double precision as destination_lng,
  l.weight_tons,
  l.load_type,
  l.vehicle_type_required,
  l.pickup_datetime,
  l.pickup_window_hours,
  l.offered_price,
  l.status,
  p.full_name as shipper_name,
  p.rating_avg as shipper_rating
from loads l
join profiles p on p.id = l.shipper_id
where l.status in ('posted', 'matched')
  and p.account_status = 'active'
  and p.role = 'shipper';

comment on view public_open_loads is
  'Non-sensitive load fields exposed for cross-user discovery. Excludes shipper_id, exact address label, special instructions and exact coordinates (rounded to ~city level).';

revoke all on public_available_trucks from anon;
revoke all on public_open_loads from anon;
grant select on public_available_trucks to authenticated;
grant select on public_open_loads to authenticated;
