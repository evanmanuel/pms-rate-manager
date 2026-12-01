-- Evansen Co Living PMS — Bank Account finance model.
-- • Money methods: Bank Transfer or OTA Collect (cash is banked and recorded as Bank Transfer; QRIS not used).
-- • Security deposit is money in Guest Payment → type "Deposit" (Bank Transfer). A refund is a minus Deposit.
--   A charge can be paid "From deposit" (no bank movement). reservations.security_deposit is kept by the
--   database as: Deposit payments (in − refunded) − payments made From deposit.
-- • Refunds and expenses are always Bank Transfer.
-- • Expense types: Electricity, Misc, Bank Fee, Salary, Owner (Owner: plus = top-up in, minus = withdrawal out).
-- Run once in Supabase SQL Editor. Safe to re-run.

-- 1) Old methods → Bank Transfer ------------------------------------------------------------------
alter table public.reservation_misc_payments disable trigger ota_payout_guard;   -- it blocks edits to payments
update public.reservation_misc_payments set method = 'Bank Transfer'
  where method is null or method in ('Cash', 'QRIS');
alter table public.reservation_misc_payments enable trigger ota_payout_guard;
update public.reservation_charges set method = 'Bank Transfer' where kind = 'Refund';
update public.expenses set method = 'Bank Transfer' where method <> 'Bank Transfer';

-- 2) Guest Payments: Deposit type, From deposit method, minus only for Deposit ---------------------
alter table public.reservation_misc_payments alter column method set default 'Bank Transfer';
alter table public.reservation_misc_payments drop constraint if exists reservation_misc_payments_kind_check;
alter table public.reservation_misc_payments add constraint reservation_misc_payments_kind_check
  check (kind in ('Room', 'Electricity', 'Misc', 'Deposit'));
alter table public.reservation_misc_payments drop constraint if exists reservation_misc_payments_positive_check;
alter table public.reservation_misc_payments add constraint reservation_misc_payments_positive_check
  check (amount > 0 or (kind = 'Deposit' and amount <> 0));
alter table public.reservation_misc_payments drop constraint if exists reservation_misc_payments_method_check;
alter table public.reservation_misc_payments add constraint reservation_misc_payments_method_check
  check (method in ('Bank Transfer', 'OTA Collect', 'From deposit', 'Internal')
         and (kind <> 'Deposit' or method = 'Bank Transfer'));

-- 3) Refunds: Bank Transfer only -------------------------------------------------------------------
alter table public.reservation_charges drop constraint if exists reservation_charges_method_check;
alter table public.reservation_charges add constraint reservation_charges_method_check
  check ((kind = 'Refund' and method = 'Bank Transfer') or (kind <> 'Refund' and method is null));

-- 4) Expenses: new types, Owner can be minus, method always Bank Transfer --------------------------
alter table public.expenses alter column method set default 'Bank Transfer';
alter table public.expenses drop constraint if exists expenses_kind_check;
alter table public.expenses add constraint expenses_kind_check
  check (kind in ('Electricity', 'Misc', 'Bank Fee', 'Salary', 'Owner'));
alter table public.expenses drop constraint if exists expenses_amount_check;
alter table public.expenses add constraint expenses_amount_check
  check (amount > 0 or (kind = 'Owner' and amount <> 0));
alter table public.expenses drop constraint if exists expenses_method_check;
alter table public.expenses add constraint expenses_method_check check (method = 'Bank Transfer');

-- 5) Deposit held = deposits in − refunded − used From deposit -------------------------------------
create or replace function public.deposit_held(p_res uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when kind = 'Deposit' then amount
                           when method = 'From deposit' then -amount else 0 end), 0)
  from reservation_misc_payments where reservation_id = p_res;
$$;

-- Booking row keeps amount_paid (Room payments), payment_status and security_deposit in step
create or replace function public.reservation_payment_sync() returns trigger
language plpgsql set search_path = public as $$
declare paid numeric; held numeric;
begin
  select coalesce(sum(amount), 0) into paid
  from reservation_misc_payments where reservation_id = new.id and kind = 'Room';
  new.amount_paid := paid;
  new.payment_status := case
    when paid <= 0 then 'Unpaid'
    when paid < coalesce(new.room_revenue, 0) then 'Deposit'      -- shown as "Partially Paid"
    else 'Paid' end;
  held := public.deposit_held(new.id);
  new.security_deposit := case when held > 0 then held else null end;
  return new;
end $$;

-- Any payment change refreshes the booking (fires the trigger above)
create or replace function public.room_payment_refresh() returns trigger
language plpgsql security definer set search_path = public as $$
declare rid uuid;
begin
  if tg_op = 'DELETE' then rid := old.reservation_id; else rid := new.reservation_id; end if;
  update reservations set amount_paid = amount_paid where id = rid;
  return null;
end $$;
drop trigger if exists room_payment_refresh on public.reservation_misc_payments;
create trigger room_payment_refresh after insert or update or delete on public.reservation_misc_payments
  for each row execute function public.room_payment_refresh();

-- A deposit refund or a "From deposit" payment can't be more than the deposit held;
-- a deposit can't be removed once part of it was refunded or used.
create or replace function public.deposit_guard() returns trigger
language plpgsql security definer set search_path = public as $$
declare held numeric; fmt text;
begin
  if tg_op = 'DELETE' then
    -- whole booking being deleted (cascade): nothing to protect
    if not exists (select 1 from reservations where id = old.reservation_id) then return old; end if;
    if old.kind = 'Deposit' and old.amount > 0 then
      held := public.deposit_held(old.reservation_id);
      if held - old.amount < 0 then
        raise exception 'This deposit was already refunded or used for charges. Remove the refund / "From deposit" payment first.';
      end if;
    end if;
    return old;
  end if;
  held := public.deposit_held(new.reservation_id);
  fmt := replace(to_char(greatest(held, 0), 'FM999,999,999,990'), ',', '.');
  if new.kind = 'Deposit' and new.amount < 0 and held + new.amount < 0 then
    raise exception 'A deposit refund cannot be more than the deposit held (IDR %).', fmt;
  end if;
  if new.method = 'From deposit' and new.amount > held then
    raise exception 'Not enough deposit held for this payment (IDR % held).', fmt;
  end if;
  return new;
end $$;
drop trigger if exists deposit_guard on public.reservation_misc_payments;
create trigger deposit_guard before insert or delete on public.reservation_misc_payments
  for each row execute function public.deposit_guard();

-- 6) Refund to guest: at most the bank money received (deposits and From deposit not included) -----
create or replace function public.charge_refund_check() returns trigger
language plpgsql security definer set search_path = public as $$
declare received numeric; refunded numeric;
begin
  if new.kind <> 'Refund' then return new; end if;
  select coalesce(sum(amount), 0) into received from reservation_misc_payments
    where reservation_id = new.reservation_id and kind <> 'Deposit' and coalesce(method, '') <> 'From deposit';
  select coalesce(-sum(amount), 0) into refunded from reservation_charges where reservation_id = new.reservation_id and kind = 'Refund';
  if refunded + (-new.amount) > received then
    raise exception 'A refund cannot be more than the money received on this booking (IDR %). Already refunded: IDR %. To return a security deposit, use Guest Payment → Deposit with a minus amount.',
      replace(to_char(received, 'FM999,999,999,990'), ',', '.'), replace(to_char(refunded, 'FM999,999,999,990'), ',', '.');
  end if;
  return new;
end $$;

-- 7) Cancel with money: keep the payments as a Misc cancellation charge; a held deposit is kept too
create or replace function public.cancel_with_misc(p_id uuid) returns void
language plpgsql set search_path = public as $$
declare
  r     reservations;
  today date := (now() at time zone 'Asia/Makassar')::date;
  stay  text;
  held  numeric;
begin
  select * into r from reservations where id = p_id for update;
  if not found then raise exception 'Reservation not found.'; end if;
  if r.status = 'Cancelled' then raise exception 'This reservation is already cancelled.'; end if;
  if r.status in ('Checked-in', 'Checked-out') then raise exception 'A checked-in or checked-out reservation cannot be cancelled.'; end if;

  stay := r.room_night || ' room night' || case when r.room_night = 1 then '' else 's' end
          || ' (' || to_char(r.arrival_date, 'DD Mon YYYY') || ' – ' || to_char(r.departure_date, 'DD Mon YYYY') || ')';

  if coalesce(r.amount_paid, 0) > 0 then
    insert into reservation_charges (reservation_id, charged_on, kind, amount, notes)
      values (r.id, today, 'Misc', r.amount_paid, 'Cancellation room charge – ' || stay);
  end if;
  held := public.deposit_held(r.id);
  if held > 0 then
    insert into reservation_charges (reservation_id, charged_on, kind, amount, notes)
      values (r.id, today, 'Misc', held, 'Cancellation security deposit charge – ' || stay);
    insert into reservation_misc_payments (reservation_id, paid_on, kind, method, amount, notes)
      values (r.id, today, 'Misc', 'From deposit', held, 'Security deposit kept – cancellation, ' || stay);
  end if;

  update reservations set status = 'Cancelled' where id = r.id;
end $$;
revoke all on function public.cancel_with_misc(uuid) from public;
grant execute on function public.cancel_with_misc(uuid) to authenticated;

-- 8) Deposits typed in the old deposit field become Deposit payments (once), then every booking is refreshed
insert into public.reservation_misc_payments (reservation_id, paid_on, kind, method, amount, notes, created_by)
select r.id, (now() at time zone 'Asia/Makassar')::date, 'Deposit', 'Bank Transfer', r.security_deposit,
       'Security deposit (moved from the old deposit field)', 'system'
from public.reservations r
where coalesce(r.security_deposit, 0) > 0 and r.status <> 'Cancelled'
  and not exists (select 1 from public.reservation_misc_payments p where p.reservation_id = r.id and p.kind = 'Deposit');
update public.reservations set amount_paid = amount_paid where status <> 'Cancelled';   -- cancelled bookings are locked

select 'bank account model ready' as status,
       (select count(*) from reservations where security_deposit is not null) as bookings_with_deposit,
       (select count(*) from reservation_misc_payments where method not in ('Bank Transfer', 'OTA Collect', 'From deposit')) as other_methods_left;
