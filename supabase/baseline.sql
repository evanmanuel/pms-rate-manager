-- Full structure for a NEW, EMPTY project (test copy). Refuses to run where the PMS already exists.
begin;
do $$ begin if to_regclass('public.reservations') is not null then raise exception 'STOP: this project already has a PMS'; end if; end $$;
--
-- PostgreSQL database dump
--


-- Dumped from database version 16.16 (Ubuntu 16.16-0ubuntu0.24.04.1)
-- Dumped by pg_dump version 16.16 (Ubuntu 16.16-0ubuntu0.24.04.1)

SET LOCAL statement_timeout = 0;
SET LOCAL lock_timeout = 0;
SET LOCAL idle_in_transaction_session_timeout = 0;
SET LOCAL client_encoding = 'UTF8';
SET LOCAL standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', true);
SET LOCAL check_function_bodies = false;
SET LOCAL xmloption = content;
SET LOCAL client_min_messages = warning;
SET LOCAL row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--



--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--



--
-- Name: app_can_read(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_can_read() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select app_role(app_property_id()) is not null;
$$;


--
-- Name: app_can_write(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_can_write() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce((select case app_role(x.id) when 'admin' then x.status <> 'archived'
                                              else app_role(x.id) is not null and x.status in ('setup','trial','active','grace') end
                   from properties x where x.id = app_property_id()), false);
$$;


--
-- Name: app_is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select exists (select 1 from platform_admins where user_id = auth.uid());
$$;


--
-- Name: app_manages(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_manages() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select coalesce(app_role(app_property_id()) in ('admin','owner'), false);
$$;


--
-- Name: app_property_id(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_property_id() RETURNS uuid
    LANGUAGE plpgsql STABLE
    SET search_path TO 'public'
    AS $$
begin
  return (nullif(current_setting('request.headers', true), '')::json ->> 'x-property-id')::uuid;
exception when others then return null;
end $$;


--
-- Name: app_role(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_role(p uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select case when app_is_admin() and exists (select 1 from properties where id = p) then 'admin'
              else (select m.role from property_members m join properties x on x.id = m.property_id
                    where m.property_id = p and m.user_id = auth.uid()
                      and x.status <> 'archived'
                      and (x.status <> 'setup' or m.role = 'owner')) end;
$$;


--
-- Name: app_today(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.app_today(p uuid DEFAULT public.app_property_id()) RETURNS date
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
  select (now() at time zone coalesce((select timezone from properties where id = p), 'Asia/Makassar'))::date;
$$;


--
-- Name: cal_sync_notify(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cal_sync_notify(rid uuid, pid uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public', 'extensions'
    AS $$
declare c calendar_sync;
begin
  if rid is null or not exists (select 1 from google_connection where property_id = pid and calendar_id is not null and refresh_token is not null) then
    return;   -- calendar not turned on for this property
  end if;
  select * into c from calendar_sync where id = 1;
  if c.function_url is null then return; end if;
  perform net.http_post(
    url     := c.function_url,
    body    := jsonb_build_object('action', 'cal-sync', 'reservation_id', rid, 'property_id', pid),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cal-sync', c.secret));
end $$;


--
-- Name: cal_sync_trg(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cal_sync_trg() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare rid uuid; pid uuid;
begin
  if tg_table_name = 'reservations' then
    rid := case when tg_op = 'DELETE' then old.id else new.id end;
  elsif tg_table_name = 'reservation_history' then
    if new.action <> 'Confirmation email sent' then return null; end if;
    rid := new.reservation_id;
  elsif tg_table_name = 'reservation_files' then
    if (case when tg_op = 'DELETE' then old.category else new.category end) <> 'Passport' then return null; end if;
    rid := case when tg_op = 'DELETE' then old.reservation_id else new.reservation_id end;
  else
    rid := case when tg_op = 'DELETE' then old.reservation_id else new.reservation_id end;
  end if;
  pid := case when tg_op = 'DELETE' then old.property_id else new.property_id end;
  perform cal_sync_notify(rid, pid);
  return null;
end $$;


--
-- Name: cancel_with_misc(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.cancel_with_misc(p_id uuid) RETURNS void
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  r     reservations;
  today date;
  stay  text;
  held  numeric;
begin
  select * into r from reservations where id = p_id for update;
  if not found then raise exception 'Reservation not found.'; end if;
  today := app_today(r.property_id);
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


--
-- Name: charge_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.charge_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  who text := coalesce(auth.jwt() ->> 'email', 'system');
  r   public.reservation_charges;
  txt text;
begin
  if tg_op = 'DELETE' then r := old; else r := new; end if;
  if not exists (select 1 from reservations where id = r.reservation_id) then return null; end if;   -- whole booking being deleted
  txt := r.kind || case when r.kind in ('Rebate', 'Refund') then '' else ' charge' end || ' · '
         || case when r.amount < 0 then '−IDR ' else 'IDR ' end
         || replace(to_char(abs(r.amount), 'FM999,999,999,999'), ',', '.')
         || case when r.method is not null then ' · ' || r.method else '' end
         || ' · ' || to_char(r.charged_on, 'DD Mon YYYY') || ' · ' || r.notes;
  insert into reservation_history (reservation_id, changed_by, action, changes)
  values (r.reservation_id, who,
          case when tg_op = 'DELETE' then 'Charge removed' else 'Charge added' end,
          jsonb_build_object('charge', jsonb_build_object(
            'old', case when tg_op = 'DELETE' then to_jsonb(txt) else null end,
            'new', case when tg_op = 'DELETE' then null else to_jsonb(txt) end)));
  return null;
end $$;


--
-- Name: charge_refund_check(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.charge_refund_check() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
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


--
-- Name: deposit_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.deposit_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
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


--
-- Name: deposit_held(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.deposit_held(p_res uuid) RETURNS numeric
    LANGUAGE sql STABLE
    SET search_path TO 'public'
    AS $$
  select coalesce(sum(case when kind = 'Deposit' then amount
                           when method = 'From deposit' then -amount else 0 end), 0)
  from reservation_misc_payments where reservation_id = p_res;
$$;


--
-- Name: keepalive(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.keepalive() RETURNS integer
    LANGUAGE sql STABLE
    AS $$select 1$$;


--
-- Name: mark_no_shows(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.mark_no_shows() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  n integer := 0;
  m integer;
  r record;
  note text;
begin
  update reservations x set status = 'No-show' from properties p
  where p.id = x.property_id and p.status <> 'archived'
    and x.status = 'New Reservation' and x.arrival_date < (now() at time zone p.timezone)::date;
  get diagnostics m = row_count;
  n := n + m;

  for r in
    select x.*, (now() at time zone p.timezone)::date as today from reservations x join properties p on p.id = x.property_id
    where p.status <> 'archived' and x.status = 'No-show' and x.departure_date < (now() at time zone p.timezone)::date and coalesce(x.amount_paid, 0) > 0
      and not exists (select 1 from reservation_charges c where c.reservation_id = x.id and c.notes like 'Cancellation charge – No Show%')
  loop
    note := 'Cancellation charge – No Show, ' || r.room_night || ' room night' || case when r.room_night = 1 then '' else 's' end
            || ' (' || to_char(r.arrival_date, 'DD Mon YYYY') || ' – ' || to_char(r.departure_date, 'DD Mon YYYY') || ')';
    if coalesce(r.security_deposit, 0) > 0 then
      note := note || '. A security deposit of IDR ' || replace(to_char(r.security_deposit, 'FM999,999,999,999'), ',', '.')
              || ' was on record — refund it to the guest.';
    end if;
    insert into reservation_charges (reservation_id, charged_on, kind, amount, notes, created_by)
      values (r.id, r.today, 'Misc', r.amount_paid, note, 'system');
    n := n + 1;
  end loop;
  return n;
end $$;


--
-- Name: misc_payment_log(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.misc_payment_log() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  who text := coalesce(auth.jwt() ->> 'email', 'system');
  r   public.reservation_misc_payments;
  txt text;
begin
  if tg_op = 'DELETE' then r := old; else r := new; end if;
  if not exists (select 1 from reservations where id = r.reservation_id) then return null; end if;   -- whole booking being deleted
  txt := r.kind || ' Payment · ' || case when r.amount < 0 then '−IDR ' else 'IDR ' end
         || replace(to_char(abs(r.amount), 'FM999,999,999,999'), ',', '.') || ' · ' || coalesce(r.method, '—')
         || ' · ' || to_char(r.paid_on, 'DD Mon YYYY') || ' · ' || r.notes;
  insert into reservation_history (reservation_id, changed_by, action, changes)
  values (r.reservation_id, who,
          case when tg_op = 'DELETE' then 'Payment removed' else 'Payment added' end,
          jsonb_build_object('payment', jsonb_build_object(
            'old', case when tg_op = 'DELETE' then to_jsonb(txt) else null end,
            'new', case when tg_op = 'DELETE' then null else to_jsonb(txt) end)));
  return null;
end $$;


--
-- Name: misc_refund_check(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.misc_refund_check() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare received numeric; refunded numeric;
begin
  if new.amount >= 0 then return new; end if;
  select coalesce(r.amount_paid, 0)
         + coalesce((select sum(amount) from reservation_misc_payments where reservation_id = r.id and amount > 0), 0)
    into received from reservations r where r.id = new.reservation_id;
  select coalesce(-sum(amount), 0) into refunded from reservation_misc_payments where reservation_id = new.reservation_id and amount < 0;
  if coalesce(received, 0) <= 0 then
    raise exception 'A refund is only possible after money has been received on this booking.';
  end if;
  if refunded + (-new.amount) > received then
    raise exception 'Refunds cannot be more than the money received on this booking (IDR %). Already refunded: IDR %.',
      replace(to_char(received, 'FM999,999,999,999'), ',', '.'), replace(to_char(refunded, 'FM999,999,999,990'), ',', '.');
  end if;
  return new;
end $$;


--
-- Name: ota_payout_guard(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.ota_payout_guard() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare who text := coalesce(auth.jwt() ->> 'email', 'system'); txt text;
begin
  if (to_jsonb(new) - 'ota_received_on' - 'ota_received_by')
     is distinct from (to_jsonb(old) - 'ota_received_on' - 'ota_received_by') then
    raise exception 'Only the OTA payout details of a payment can be changed. Delete and re-enter the payment instead.';
  end if;
  if new.ota_received_on is not null and coalesce(old.method, '') <> 'OTA Collect' then
    raise exception 'Only OTA Collect payments can be marked as received from the OTA.';
  end if;
  if new.ota_received_on is null then new.ota_received_by := null;
  else new.ota_received_by := who; end if;

  if new.ota_received_on is distinct from old.ota_received_on then
    txt := new.kind || ' Payment IDR ' || replace(to_char(new.amount, 'FM999,999,999,999'), ',', '.') || ' (' || new.notes || ')'
        || case when new.ota_received_on is null then ' — OTA payout mark removed'
                else ' — OTA payout received ' || to_char(new.ota_received_on, 'DD Mon YYYY') end;
    insert into reservation_history (reservation_id, changed_by, action, changes)
    values (new.reservation_id, who, case when new.ota_received_on is null then 'OTA payout undone' else 'OTA payout received' end,
            jsonb_build_object('payment', jsonb_build_object('old', null, 'new', to_jsonb(txt))));
  end if;
  return new;
end $$;


--
-- Name: property_fixed(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.property_fixed() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
begin new.property_id := old.property_id; return new; end $$;


--
-- Name: property_from_booking(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.property_from_booking() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare pid uuid;
begin
  select property_id into pid from reservations where id = new.reservation_id;
  if pid is null or (auth.uid() is not null and pid is distinct from app_property_id()) then
    raise exception 'Reservation not found.';
  end if;
  new.property_id := pid;
  return new;
end $$;


--
-- Name: reservation_before_update(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reservation_before_update() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare
  renaming boolean := coalesce(current_setting('app.room_rename', true), 'off') = 'on';
begin
  if old.status = 'Cancelled' and not renaming then
    -- A cancelled booking is final. Only internal notes may still be added.
    if (to_jsonb(new) - 'notes' - 'updated_at' - 'updated_by')
       is distinct from (to_jsonb(old) - 'notes' - 'updated_at' - 'updated_by') then
      raise exception 'This reservation is cancelled and can no longer be changed. Please create a new booking.';
    end if;
  end if;
  if new.confirmation_number is distinct from old.confirmation_number then
    raise exception 'The confirmation number cannot be changed.';
  end if;
  new.updated_at := now();
  new.updated_by := coalesce(auth.jwt() ->> 'email', 'system');
  return new;
end $$;


--
-- Name: reservation_log_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reservation_log_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare
  who     text  := coalesce(auth.jwt() ->> 'email', 'system');
  diff    jsonb := '{}'::jsonb;
  k       text;
  tracked text[] := array['guest_name','country','guest_email','guest_phone','guests',
                          'emergency_contact_name','emergency_contact_phone',
                          'arrival_date','departure_date','room_name','rate','channel',
                          'status','rate_type','security_deposit',
                          'notes','room_night','room_revenue'];
  act     text;
begin
  if tg_op = 'INSERT' then
    insert into reservation_history (reservation_id, changed_by, action)
    values (new.id, who, 'Created');
    return new;
  end if;

  foreach k in array tracked loop
    if (to_jsonb(old) -> k) is distinct from (to_jsonb(new) -> k) then
      diff := diff || jsonb_build_object(k, jsonb_build_object('old', to_jsonb(old) -> k, 'new', to_jsonb(new) -> k));
    end if;
  end loop;
  if diff = '{}'::jsonb then return new; end if;

  act := case
           when coalesce(current_setting('app.room_rename', true), 'off') = 'on' then 'Room renamed'
           when new.status = 'Cancelled' and old.status is distinct from 'Cancelled' then 'Cancelled'
           when diff ? 'status' and (diff - 'status') = '{}'::jsonb then 'Status changed'
           when (diff - 'room_name' - 'arrival_date' - 'departure_date') = '{}'::jsonb then 'Moved'
           else 'Edited'
         end;

  insert into reservation_history (reservation_id, changed_by, action, changes)
  values (new.id, who, act, diff);
  return new;
end $$;


--
-- Name: reservation_payment_sync(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.reservation_payment_sync() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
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


--
-- Name: room_payment_refresh(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.room_payment_refresh() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
declare rid uuid;
begin
  if tg_op = 'DELETE' then rid := old.reservation_id; else rid := new.reservation_id; end if;
  update reservations set amount_paid = amount_paid where id = rid;
  return null;
end $$;


--
-- Name: rooms_after_rename(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rooms_after_rename() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO 'public'
    AS $$
begin
  if new.name is distinct from old.name then
    perform set_config('app.room_rename', 'on', true);
    update reservations set room_name = new.name where property_id = new.property_id and room_name = old.name;
    perform set_config('app.room_rename', 'off', true);
  end if;
  return new;
end $$;


--
-- Name: rooms_before_change(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rooms_before_change() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'public'
    AS $$
declare lim integer;
begin
  if tg_op = 'DELETE' then
    if exists (select 1 from properties where id = old.property_id)
       and exists (select 1 from reservations where property_id = old.property_id and room_name = old.name) then
      raise exception 'Room "%" has reservations and cannot be removed. Rename it instead.', old.name;
    end if;
    return old;
  end if;
  new.name := btrim(coalesce(new.name, ''));
  if new.name = '' then raise exception 'Room name cannot be empty.'; end if;
  if exists (select 1 from rooms where property_id = new.property_id and lower(name) = lower(new.name) and id <> new.id) then
    raise exception 'A room named "%" already exists.', new.name;
  end if;
  if tg_op = 'INSERT' then
    perform pg_advisory_xact_lock(hashtext(new.property_id::text));   -- two people adding at once can't pass the limit
    select max_rooms into lim from properties where id = new.property_id;
    if (select count(*) from rooms where property_id = new.property_id) >= lim then
      raise exception 'This plan allows % rooms. Contact Evansen PMS to add more.', lim;
    end if;
  end if;
  return new;
end $$;


SET LOCAL default_tablespace = '';

SET LOCAL default_table_access_method = heap;

--
-- Name: app_settings; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.app_settings (
    key text NOT NULL,
    value jsonb DEFAULT '{}'::jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_by text,
    property_id uuid DEFAULT public.app_property_id() NOT NULL
);


--
-- Name: calendar_sync; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.calendar_sync (
    id integer DEFAULT 1 NOT NULL,
    secret text DEFAULT replace(((gen_random_uuid())::text || (gen_random_uuid())::text), '-'::text, ''::text) NOT NULL,
    last_sync_at timestamp with time zone,
    last_error text,
    function_url text,
    CONSTRAINT calendar_sync_id_check CHECK ((id = 1))
);


--
-- Name: channels; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.channels (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    created_at timestamp without time zone DEFAULT now(),
    property_id uuid DEFAULT public.app_property_id() NOT NULL
);


--
-- Name: expenses; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.expenses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    spent_on date DEFAULT public.app_today() NOT NULL,
    kind text NOT NULL,
    amount numeric NOT NULL,
    method text DEFAULT 'Bank Transfer'::text NOT NULL,
    notes text NOT NULL,
    created_by text DEFAULT (auth.jwt() ->> 'email'::text),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    property_id uuid DEFAULT public.app_property_id() NOT NULL,
    CONSTRAINT expenses_amount_check CHECK (((amount > (0)::numeric) OR ((kind = 'Owner'::text) AND (amount <> (0)::numeric)))),
    CONSTRAINT expenses_kind_check CHECK ((kind = ANY (ARRAY['Electricity'::text, 'Misc'::text, 'Bank Fee'::text, 'Salary'::text, 'Owner'::text]))),
    CONSTRAINT expenses_method_check CHECK ((method = 'Bank Transfer'::text)),
    CONSTRAINT expenses_notes_check CHECK ((length(btrim(notes)) > 0))
);


--
-- Name: google_connection; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.google_connection (
    email text,
    refresh_token text,
    scopes text,
    root_folder_id text,
    connected_at timestamp with time zone,
    connected_by text,
    calendar_id text,
    property_id uuid NOT NULL
);


--
-- Name: platform_admins; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.platform_admins (
    user_id uuid NOT NULL
);


--
-- Name: properties; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.properties (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    status text DEFAULT 'setup'::text NOT NULL,
    max_rooms integer DEFAULT 5 NOT NULL,
    timezone text DEFAULT 'Asia/Makassar'::text NOT NULL,
    tagline text,
    address text,
    phone text,
    email text,
    map_url text,
    logo_url text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT properties_max_rooms_check CHECK (((max_rooms >= 1) AND (max_rooms <= 500))),
    CONSTRAINT properties_name_check CHECK (((length(btrim(name)) >= 1) AND (length(btrim(name)) <= 60))),
    CONSTRAINT properties_status_check CHECK ((status = ANY (ARRAY['setup'::text, 'trial'::text, 'active'::text, 'grace'::text, 'view_only'::text, 'archived'::text]))),
    CONSTRAINT properties_timezone_check CHECK ((timezone = ANY (ARRAY['Asia/Jakarta'::text, 'Asia/Makassar'::text, 'Asia/Jayapura'::text])))
);


--
-- Name: property_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.property_members (
    property_id uuid NOT NULL,
    user_id uuid NOT NULL,
    email text NOT NULL,
    role text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT property_members_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'staff'::text])))
);


--
-- Name: reservation_charges; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reservation_charges (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    reservation_id uuid NOT NULL,
    charged_on date DEFAULT public.app_today() NOT NULL,
    kind text NOT NULL,
    amount numeric NOT NULL,
    notes text NOT NULL,
    created_by text DEFAULT (auth.jwt() ->> 'email'::text),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    method text,
    property_id uuid NOT NULL,
    CONSTRAINT reservation_charges_kind_check CHECK ((kind = ANY (ARRAY['Electricity'::text, 'Misc'::text, 'Rebate'::text, 'Refund'::text]))),
    CONSTRAINT reservation_charges_method_check CHECK ((((kind = 'Refund'::text) AND (method = 'Bank Transfer'::text)) OR ((kind <> 'Refund'::text) AND (method IS NULL)))),
    CONSTRAINT reservation_charges_notes_check CHECK ((length(btrim(notes)) > 0)),
    CONSTRAINT reservation_charges_sign_check CHECK ((((kind = ANY (ARRAY['Electricity'::text, 'Misc'::text])) AND (amount > (0)::numeric)) OR ((kind = ANY (ARRAY['Rebate'::text, 'Refund'::text])) AND (amount < (0)::numeric))))
);


--
-- Name: reservation_drive_folders; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reservation_drive_folders (
    reservation_id uuid NOT NULL,
    folder_id text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    property_id uuid NOT NULL
);


--
-- Name: reservation_files; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reservation_files (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    reservation_id uuid NOT NULL,
    drive_file_id text NOT NULL,
    name text NOT NULL,
    mime_type text,
    size_bytes bigint,
    category text DEFAULT 'Other'::text NOT NULL,
    uploaded_by text,
    uploaded_at timestamp with time zone DEFAULT now() NOT NULL,
    property_id uuid NOT NULL,
    CONSTRAINT reservation_files_category_check CHECK ((category = ANY (ARRAY['Passport'::text, 'Payment slip'::text, 'Other'::text, 'Invoice'::text])))
);


--
-- Name: reservation_history; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reservation_history (
    id bigint NOT NULL,
    reservation_id uuid NOT NULL,
    changed_at timestamp with time zone DEFAULT now() NOT NULL,
    changed_by text,
    action text NOT NULL,
    changes jsonb,
    property_id uuid NOT NULL
);


--
-- Name: reservation_history_id_seq; Type: SEQUENCE; Schema: public; Owner: -
--

ALTER TABLE public.reservation_history ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME public.reservation_history_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: reservation_misc_payments; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reservation_misc_payments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    reservation_id uuid NOT NULL,
    paid_on date DEFAULT public.app_today() NOT NULL,
    amount numeric NOT NULL,
    notes text NOT NULL,
    created_by text DEFAULT (auth.jwt() ->> 'email'::text),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    kind text DEFAULT 'Misc'::text NOT NULL,
    method text DEFAULT 'Bank Transfer'::text,
    ota_received_on date,
    ota_received_by text,
    property_id uuid NOT NULL,
    CONSTRAINT reservation_misc_payments_amount_nonzero CHECK ((amount <> (0)::numeric)),
    CONSTRAINT reservation_misc_payments_kind_check CHECK ((kind = ANY (ARRAY['Room'::text, 'Electricity'::text, 'Misc'::text, 'Deposit'::text]))),
    CONSTRAINT reservation_misc_payments_method_check CHECK (((method = ANY (ARRAY['Bank Transfer'::text, 'OTA Collect'::text, 'From deposit'::text, 'Internal'::text])) AND ((kind <> 'Deposit'::text) OR (method = 'Bank Transfer'::text)))),
    CONSTRAINT reservation_misc_payments_notes_check CHECK ((length(btrim(notes)) > 0)),
    CONSTRAINT reservation_misc_payments_positive_check CHECK (((amount > (0)::numeric) OR ((kind = 'Deposit'::text) AND (amount <> (0)::numeric))))
);


--
-- Name: reservations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.reservations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    confirmation_number text NOT NULL,
    created_date date DEFAULT CURRENT_DATE,
    status text DEFAULT 'New Reservation'::text,
    guest_name text NOT NULL,
    arrival_date date NOT NULL,
    departure_date date NOT NULL,
    rate numeric NOT NULL,
    country text,
    channel text,
    room_name text,
    arrival_month text,
    room_night integer,
    room_revenue numeric,
    guest_email text,
    guest_phone text,
    guests integer DEFAULT 1,
    notes text,
    payment_status text DEFAULT 'Unpaid'::text,
    updated_at timestamp with time zone,
    updated_by text,
    amount_paid numeric DEFAULT 0 NOT NULL,
    emergency_contact_name text,
    emergency_contact_phone text,
    rate_type text DEFAULT 'per_night'::text NOT NULL,
    security_deposit numeric,
    property_id uuid DEFAULT public.app_property_id() NOT NULL,
    CONSTRAINT reservations_min_one_night CHECK ((departure_date > arrival_date)),
    CONSTRAINT reservations_rate_type_check CHECK ((rate_type = ANY (ARRAY['per_night'::text, 'total'::text]))),
    CONSTRAINT reservations_security_deposit_check CHECK (((security_deposit IS NULL) OR (security_deposit >= (0)::numeric)))
);


--
-- Name: rooms; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.rooms (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    created_at timestamp without time zone DEFAULT now(),
    description text,
    property_id uuid DEFAULT public.app_property_id() NOT NULL,
    CONSTRAINT rooms_description_max_30 CHECK (((description IS NULL) OR (char_length(description) <= 30)))
);


--
-- Name: todo_dismissals; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.todo_dismissals (
    key text NOT NULL,
    label text,
    dismissed_by text DEFAULT (auth.jwt() ->> 'email'::text),
    dismissed_at timestamp with time zone DEFAULT now() NOT NULL,
    property_id uuid DEFAULT public.app_property_id() NOT NULL
);


--
-- Name: app_settings app_settings_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_settings
    ADD CONSTRAINT app_settings_pkey PRIMARY KEY (property_id, key);


--
-- Name: calendar_sync calendar_sync_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.calendar_sync
    ADD CONSTRAINT calendar_sync_pkey PRIMARY KEY (id);


--
-- Name: channels channels_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.channels
    ADD CONSTRAINT channels_pkey PRIMARY KEY (id);


--
-- Name: expenses expenses_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_pkey PRIMARY KEY (id);


--
-- Name: google_connection google_connection_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.google_connection
    ADD CONSTRAINT google_connection_pkey PRIMARY KEY (property_id);


--
-- Name: platform_admins platform_admins_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.platform_admins
    ADD CONSTRAINT platform_admins_pkey PRIMARY KEY (user_id);


--
-- Name: properties properties_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.properties
    ADD CONSTRAINT properties_pkey PRIMARY KEY (id);


--
-- Name: property_members property_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.property_members
    ADD CONSTRAINT property_members_pkey PRIMARY KEY (property_id, user_id);


--
-- Name: reservation_charges reservation_charges_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_charges
    ADD CONSTRAINT reservation_charges_pkey PRIMARY KEY (id);


--
-- Name: reservation_drive_folders reservation_drive_folders_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_drive_folders
    ADD CONSTRAINT reservation_drive_folders_pkey PRIMARY KEY (reservation_id);


--
-- Name: reservation_files reservation_files_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_files
    ADD CONSTRAINT reservation_files_pkey PRIMARY KEY (id);


--
-- Name: reservation_history reservation_history_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_history
    ADD CONSTRAINT reservation_history_pkey PRIMARY KEY (id);


--
-- Name: reservation_misc_payments reservation_misc_payments_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_misc_payments
    ADD CONSTRAINT reservation_misc_payments_pkey PRIMARY KEY (id);


--
-- Name: reservations reservations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservations
    ADD CONSTRAINT reservations_pkey PRIMARY KEY (id);


--
-- Name: rooms rooms_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rooms
    ADD CONSTRAINT rooms_pkey PRIMARY KEY (id);


--
-- Name: todo_dismissals todo_dismissals_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.todo_dismissals
    ADD CONSTRAINT todo_dismissals_pkey PRIMARY KEY (property_id, key);


--
-- Name: channels_property_name_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX channels_property_name_idx ON public.channels USING btree (property_id, lower(name));


--
-- Name: charges_property_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX charges_property_idx ON public.reservation_charges USING btree (property_id, charged_on);


--
-- Name: expenses_property_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expenses_property_idx ON public.expenses USING btree (property_id, spent_on);


--
-- Name: expenses_spent_on_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX expenses_spent_on_idx ON public.expenses USING btree (spent_on);


--
-- Name: files_property_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX files_property_idx ON public.reservation_files USING btree (property_id);


--
-- Name: history_property_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX history_property_idx ON public.reservation_history USING btree (property_id);


--
-- Name: misc_payments_property_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX misc_payments_property_idx ON public.reservation_misc_payments USING btree (property_id, paid_on);


--
-- Name: property_members_user_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX property_members_user_idx ON public.property_members USING btree (user_id);


--
-- Name: reservation_charges_res_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reservation_charges_res_idx ON public.reservation_charges USING btree (reservation_id);


--
-- Name: reservation_files_res_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reservation_files_res_idx ON public.reservation_files USING btree (reservation_id, uploaded_at DESC);


--
-- Name: reservation_history_res_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reservation_history_res_idx ON public.reservation_history USING btree (reservation_id, changed_at DESC);


--
-- Name: reservation_misc_payments_res_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reservation_misc_payments_res_idx ON public.reservation_misc_payments USING btree (reservation_id);


--
-- Name: reservations_property_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX reservations_property_idx ON public.reservations USING btree (property_id, arrival_date);


--
-- Name: reservations_property_number_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX reservations_property_number_idx ON public.reservations USING btree (property_id, confirmation_number);


--
-- Name: rooms_property_name_idx; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX rooms_property_name_idx ON public.rooms USING btree (property_id, lower(name));


--
-- Name: app_settings aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE UPDATE ON public.app_settings FOR EACH ROW EXECUTE FUNCTION public.property_fixed();


--
-- Name: channels aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE UPDATE ON public.channels FOR EACH ROW EXECUTE FUNCTION public.property_fixed();


--
-- Name: expenses aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE UPDATE ON public.expenses FOR EACH ROW EXECUTE FUNCTION public.property_fixed();


--
-- Name: google_connection aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE UPDATE ON public.google_connection FOR EACH ROW EXECUTE FUNCTION public.property_fixed();


--
-- Name: reservation_charges aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE INSERT OR UPDATE ON public.reservation_charges FOR EACH ROW EXECUTE FUNCTION public.property_from_booking();


--
-- Name: reservation_drive_folders aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE INSERT OR UPDATE ON public.reservation_drive_folders FOR EACH ROW EXECUTE FUNCTION public.property_from_booking();


--
-- Name: reservation_files aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE INSERT OR UPDATE ON public.reservation_files FOR EACH ROW EXECUTE FUNCTION public.property_from_booking();


--
-- Name: reservation_history aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE INSERT OR UPDATE ON public.reservation_history FOR EACH ROW EXECUTE FUNCTION public.property_from_booking();


--
-- Name: reservation_misc_payments aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE INSERT OR UPDATE ON public.reservation_misc_payments FOR EACH ROW EXECUTE FUNCTION public.property_from_booking();


--
-- Name: reservations aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE UPDATE ON public.reservations FOR EACH ROW EXECUTE FUNCTION public.property_fixed();


--
-- Name: rooms aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE UPDATE ON public.rooms FOR EACH ROW EXECUTE FUNCTION public.property_fixed();


--
-- Name: todo_dismissals aa_property; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER aa_property BEFORE UPDATE ON public.todo_dismissals FOR EACH ROW EXECUTE FUNCTION public.property_fixed();


--
-- Name: reservation_charges cal_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER cal_sync AFTER INSERT OR DELETE OR UPDATE ON public.reservation_charges FOR EACH ROW EXECUTE FUNCTION public.cal_sync_trg();


--
-- Name: reservation_files cal_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER cal_sync AFTER INSERT OR DELETE ON public.reservation_files FOR EACH ROW EXECUTE FUNCTION public.cal_sync_trg();


--
-- Name: reservation_history cal_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER cal_sync AFTER INSERT ON public.reservation_history FOR EACH ROW EXECUTE FUNCTION public.cal_sync_trg();


--
-- Name: reservation_misc_payments cal_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER cal_sync AFTER INSERT OR DELETE OR UPDATE ON public.reservation_misc_payments FOR EACH ROW EXECUTE FUNCTION public.cal_sync_trg();


--
-- Name: reservations cal_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER cal_sync AFTER INSERT OR DELETE OR UPDATE ON public.reservations FOR EACH ROW EXECUTE FUNCTION public.cal_sync_trg();


--
-- Name: reservation_charges charge_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER charge_log AFTER INSERT OR DELETE ON public.reservation_charges FOR EACH ROW EXECUTE FUNCTION public.charge_log();


--
-- Name: reservation_charges charge_refund_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER charge_refund_check BEFORE INSERT ON public.reservation_charges FOR EACH ROW EXECUTE FUNCTION public.charge_refund_check();


--
-- Name: reservation_misc_payments deposit_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER deposit_guard BEFORE INSERT OR DELETE ON public.reservation_misc_payments FOR EACH ROW EXECUTE FUNCTION public.deposit_guard();


--
-- Name: reservation_misc_payments misc_payment_log; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER misc_payment_log AFTER INSERT OR DELETE ON public.reservation_misc_payments FOR EACH ROW EXECUTE FUNCTION public.misc_payment_log();


--
-- Name: reservation_misc_payments misc_refund_check; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER misc_refund_check BEFORE INSERT ON public.reservation_misc_payments FOR EACH ROW EXECUTE FUNCTION public.misc_refund_check();


--
-- Name: reservation_misc_payments ota_payout_guard; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER ota_payout_guard BEFORE UPDATE ON public.reservation_misc_payments FOR EACH ROW EXECUTE FUNCTION public.ota_payout_guard();


--
-- Name: reservations reservation_before_update; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reservation_before_update BEFORE UPDATE ON public.reservations FOR EACH ROW EXECUTE FUNCTION public.reservation_before_update();


--
-- Name: reservations reservation_log_change; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reservation_log_change AFTER INSERT OR UPDATE ON public.reservations FOR EACH ROW EXECUTE FUNCTION public.reservation_log_change();


--
-- Name: reservations reservation_payment_sync; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER reservation_payment_sync BEFORE INSERT OR UPDATE ON public.reservations FOR EACH ROW EXECUTE FUNCTION public.reservation_payment_sync();


--
-- Name: reservation_misc_payments room_payment_refresh; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER room_payment_refresh AFTER INSERT OR DELETE OR UPDATE ON public.reservation_misc_payments FOR EACH ROW EXECUTE FUNCTION public.room_payment_refresh();


--
-- Name: rooms rooms_after_rename; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER rooms_after_rename AFTER UPDATE OF name ON public.rooms FOR EACH ROW EXECUTE FUNCTION public.rooms_after_rename();


--
-- Name: rooms rooms_before_change; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER rooms_before_change BEFORE INSERT OR DELETE OR UPDATE ON public.rooms FOR EACH ROW EXECUTE FUNCTION public.rooms_before_change();


--
-- Name: app_settings app_settings_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.app_settings
    ADD CONSTRAINT app_settings_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: channels channels_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.channels
    ADD CONSTRAINT channels_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: expenses expenses_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.expenses
    ADD CONSTRAINT expenses_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: google_connection google_connection_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.google_connection
    ADD CONSTRAINT google_connection_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: platform_admins platform_admins_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.platform_admins
    ADD CONSTRAINT platform_admins_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: property_members property_members_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.property_members
    ADD CONSTRAINT property_members_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: property_members property_members_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.property_members
    ADD CONSTRAINT property_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: reservation_charges reservation_charges_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_charges
    ADD CONSTRAINT reservation_charges_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: reservation_charges reservation_charges_reservation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_charges
    ADD CONSTRAINT reservation_charges_reservation_id_fkey FOREIGN KEY (reservation_id) REFERENCES public.reservations(id) ON DELETE CASCADE;


--
-- Name: reservation_drive_folders reservation_drive_folders_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_drive_folders
    ADD CONSTRAINT reservation_drive_folders_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: reservation_drive_folders reservation_drive_folders_reservation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_drive_folders
    ADD CONSTRAINT reservation_drive_folders_reservation_id_fkey FOREIGN KEY (reservation_id) REFERENCES public.reservations(id) ON DELETE CASCADE;


--
-- Name: reservation_files reservation_files_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_files
    ADD CONSTRAINT reservation_files_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: reservation_files reservation_files_reservation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_files
    ADD CONSTRAINT reservation_files_reservation_id_fkey FOREIGN KEY (reservation_id) REFERENCES public.reservations(id) ON DELETE CASCADE;


--
-- Name: reservation_history reservation_history_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_history
    ADD CONSTRAINT reservation_history_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: reservation_history reservation_history_reservation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_history
    ADD CONSTRAINT reservation_history_reservation_id_fkey FOREIGN KEY (reservation_id) REFERENCES public.reservations(id) ON DELETE CASCADE;


--
-- Name: reservation_misc_payments reservation_misc_payments_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_misc_payments
    ADD CONSTRAINT reservation_misc_payments_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: reservation_misc_payments reservation_misc_payments_reservation_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservation_misc_payments
    ADD CONSTRAINT reservation_misc_payments_reservation_id_fkey FOREIGN KEY (reservation_id) REFERENCES public.reservations(id) ON DELETE CASCADE;


--
-- Name: reservations reservations_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.reservations
    ADD CONSTRAINT reservations_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: rooms rooms_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.rooms
    ADD CONSTRAINT rooms_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: todo_dismissals todo_dismissals_property_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.todo_dismissals
    ADD CONSTRAINT todo_dismissals_property_id_fkey FOREIGN KEY (property_id) REFERENCES public.properties(id) ON DELETE CASCADE;


--
-- Name: app_settings Add; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Add" ON public.app_settings FOR INSERT TO authenticated WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write) AND (key <> 'backup'::text)));


--
-- Name: reservation_charges Add; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Add" ON public.reservation_charges FOR INSERT TO authenticated WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: reservation_misc_payments Add; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Add" ON public.reservation_misc_payments FOR INSERT TO authenticated WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: reservations Add; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Add" ON public.reservations FOR INSERT TO authenticated WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: todo_dismissals Add; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Add" ON public.todo_dismissals FOR INSERT TO authenticated WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: app_settings Edit; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Edit" ON public.app_settings FOR UPDATE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write) AND (key <> 'backup'::text))) WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND (key <> 'backup'::text)));


--
-- Name: reservations Edit; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Edit" ON public.reservations FOR UPDATE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write))) WITH CHECK ((property_id = ( SELECT public.app_property_id() AS app_property_id)));


--
-- Name: expenses Finance adds; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Finance adds" ON public.expenses FOR INSERT TO authenticated WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: reservation_misc_payments Finance marks OTA payouts; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Finance marks OTA payouts" ON public.reservation_misc_payments FOR UPDATE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write))) WITH CHECK ((property_id = ( SELECT public.app_property_id() AS app_property_id)));


--
-- Name: expenses Finance reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Finance reads" ON public.expenses FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages)));


--
-- Name: expenses Finance removes; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Finance removes" ON public.expenses FOR DELETE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: reservations Main Admin removes; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Main Admin removes" ON public.reservations FOR DELETE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_is_admin() AS app_is_admin)));


--
-- Name: channels Manage; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Manage" ON public.channels TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write))) WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: rooms Manage; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Manage" ON public.rooms TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write))) WITH CHECK (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: properties Owner edits profile; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Owner edits profile" ON public.properties FOR UPDATE TO authenticated USING (((id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages) AND ( SELECT public.app_can_write() AS app_can_write))) WITH CHECK ((id = ( SELECT public.app_property_id() AS app_property_id)));


--
-- Name: app_settings Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.app_settings FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read) AND ((key <> 'backup'::text) OR ( SELECT public.app_is_admin() AS app_is_admin))));


--
-- Name: channels Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.channels FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: reservation_charges Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.reservation_charges FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: reservation_files Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.reservation_files FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: reservation_history Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.reservation_history FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: reservation_misc_payments Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.reservation_misc_payments FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: reservations Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.reservations FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: rooms Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.rooms FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: todo_dismissals Read; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Read" ON public.todo_dismissals FOR SELECT TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_read() AS app_can_read)));


--
-- Name: reservation_charges Remove; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Remove" ON public.reservation_charges FOR DELETE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: reservation_misc_payments Remove; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Remove" ON public.reservation_misc_payments FOR DELETE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: todo_dismissals Remove; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "Remove" ON public.todo_dismissals FOR DELETE TO authenticated USING (((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_can_write() AS app_can_write)));


--
-- Name: property_members See members; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "See members" ON public.property_members FOR SELECT TO authenticated USING (((user_id = ( SELECT auth.uid() AS uid)) OR ( SELECT public.app_is_admin() AS app_is_admin) OR ((property_id = ( SELECT public.app_property_id() AS app_property_id)) AND ( SELECT public.app_manages() AS app_manages))));


--
-- Name: properties See own properties; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "See own properties" ON public.properties FOR SELECT TO authenticated USING ((public.app_role(id) IS NOT NULL));


--
-- Name: app_settings; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.app_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: calendar_sync; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.calendar_sync ENABLE ROW LEVEL SECURITY;

--
-- Name: channels; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.channels ENABLE ROW LEVEL SECURITY;

--
-- Name: expenses; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.expenses ENABLE ROW LEVEL SECURITY;

--
-- Name: google_connection; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.google_connection ENABLE ROW LEVEL SECURITY;

--
-- Name: platform_admins; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.platform_admins ENABLE ROW LEVEL SECURITY;

--
-- Name: properties; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.properties ENABLE ROW LEVEL SECURITY;

--
-- Name: property_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.property_members ENABLE ROW LEVEL SECURITY;

--
-- Name: reservation_charges; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reservation_charges ENABLE ROW LEVEL SECURITY;

--
-- Name: reservation_drive_folders; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reservation_drive_folders ENABLE ROW LEVEL SECURITY;

--
-- Name: reservation_files; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reservation_files ENABLE ROW LEVEL SECURITY;

--
-- Name: reservation_history; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reservation_history ENABLE ROW LEVEL SECURITY;

--
-- Name: reservation_misc_payments; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reservation_misc_payments ENABLE ROW LEVEL SECURITY;

--
-- Name: reservations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.reservations ENABLE ROW LEVEL SECURITY;

--
-- Name: rooms; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.rooms ENABLE ROW LEVEL SECURITY;

--
-- Name: todo_dismissals; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.todo_dismissals ENABLE ROW LEVEL SECURITY;

--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: FUNCTION app_can_read(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_can_read() FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_can_read() TO authenticated;
GRANT ALL ON FUNCTION public.app_can_read() TO service_role;


--
-- Name: FUNCTION app_can_write(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_can_write() FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_can_write() TO authenticated;
GRANT ALL ON FUNCTION public.app_can_write() TO service_role;


--
-- Name: FUNCTION app_is_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_is_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_is_admin() TO authenticated;
GRANT ALL ON FUNCTION public.app_is_admin() TO service_role;


--
-- Name: FUNCTION app_manages(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_manages() FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_manages() TO authenticated;
GRANT ALL ON FUNCTION public.app_manages() TO service_role;


--
-- Name: FUNCTION app_property_id(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_property_id() FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_property_id() TO authenticated;
GRANT ALL ON FUNCTION public.app_property_id() TO service_role;


--
-- Name: FUNCTION app_role(p uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_role(p uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_role(p uuid) TO authenticated;
GRANT ALL ON FUNCTION public.app_role(p uuid) TO service_role;


--
-- Name: FUNCTION app_today(p uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.app_today(p uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.app_today(p uuid) TO authenticated;
GRANT ALL ON FUNCTION public.app_today(p uuid) TO service_role;


--
-- Name: FUNCTION cal_sync_notify(rid uuid, pid uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cal_sync_notify(rid uuid, pid uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.cal_sync_notify(rid uuid, pid uuid) TO service_role;


--
-- Name: FUNCTION cal_sync_trg(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.cal_sync_trg() TO anon;
GRANT ALL ON FUNCTION public.cal_sync_trg() TO authenticated;
GRANT ALL ON FUNCTION public.cal_sync_trg() TO service_role;


--
-- Name: FUNCTION cancel_with_misc(p_id uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.cancel_with_misc(p_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.cancel_with_misc(p_id uuid) TO authenticated;
GRANT ALL ON FUNCTION public.cancel_with_misc(p_id uuid) TO service_role;


--
-- Name: FUNCTION charge_log(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.charge_log() TO anon;
GRANT ALL ON FUNCTION public.charge_log() TO authenticated;
GRANT ALL ON FUNCTION public.charge_log() TO service_role;


--
-- Name: FUNCTION charge_refund_check(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.charge_refund_check() TO anon;
GRANT ALL ON FUNCTION public.charge_refund_check() TO authenticated;
GRANT ALL ON FUNCTION public.charge_refund_check() TO service_role;


--
-- Name: FUNCTION deposit_guard(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.deposit_guard() TO anon;
GRANT ALL ON FUNCTION public.deposit_guard() TO authenticated;
GRANT ALL ON FUNCTION public.deposit_guard() TO service_role;


--
-- Name: FUNCTION deposit_held(p_res uuid); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.deposit_held(p_res uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION public.deposit_held(p_res uuid) TO authenticated;
GRANT ALL ON FUNCTION public.deposit_held(p_res uuid) TO service_role;


--
-- Name: FUNCTION keepalive(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.keepalive() TO anon;
GRANT ALL ON FUNCTION public.keepalive() TO authenticated;
GRANT ALL ON FUNCTION public.keepalive() TO service_role;


--
-- Name: FUNCTION mark_no_shows(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.mark_no_shows() FROM PUBLIC;
GRANT ALL ON FUNCTION public.mark_no_shows() TO anon;
GRANT ALL ON FUNCTION public.mark_no_shows() TO authenticated;
GRANT ALL ON FUNCTION public.mark_no_shows() TO service_role;


--
-- Name: FUNCTION misc_payment_log(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.misc_payment_log() TO anon;
GRANT ALL ON FUNCTION public.misc_payment_log() TO authenticated;
GRANT ALL ON FUNCTION public.misc_payment_log() TO service_role;


--
-- Name: FUNCTION misc_refund_check(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.misc_refund_check() TO anon;
GRANT ALL ON FUNCTION public.misc_refund_check() TO authenticated;
GRANT ALL ON FUNCTION public.misc_refund_check() TO service_role;


--
-- Name: FUNCTION ota_payout_guard(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.ota_payout_guard() TO anon;
GRANT ALL ON FUNCTION public.ota_payout_guard() TO authenticated;
GRANT ALL ON FUNCTION public.ota_payout_guard() TO service_role;


--
-- Name: FUNCTION property_fixed(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.property_fixed() TO anon;
GRANT ALL ON FUNCTION public.property_fixed() TO authenticated;
GRANT ALL ON FUNCTION public.property_fixed() TO service_role;


--
-- Name: FUNCTION property_from_booking(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.property_from_booking() TO anon;
GRANT ALL ON FUNCTION public.property_from_booking() TO authenticated;
GRANT ALL ON FUNCTION public.property_from_booking() TO service_role;


--
-- Name: FUNCTION reservation_before_update(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.reservation_before_update() TO anon;
GRANT ALL ON FUNCTION public.reservation_before_update() TO authenticated;
GRANT ALL ON FUNCTION public.reservation_before_update() TO service_role;


--
-- Name: FUNCTION reservation_log_change(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.reservation_log_change() TO anon;
GRANT ALL ON FUNCTION public.reservation_log_change() TO authenticated;
GRANT ALL ON FUNCTION public.reservation_log_change() TO service_role;


--
-- Name: FUNCTION reservation_payment_sync(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.reservation_payment_sync() TO anon;
GRANT ALL ON FUNCTION public.reservation_payment_sync() TO authenticated;
GRANT ALL ON FUNCTION public.reservation_payment_sync() TO service_role;


--
-- Name: FUNCTION room_payment_refresh(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.room_payment_refresh() TO anon;
GRANT ALL ON FUNCTION public.room_payment_refresh() TO authenticated;
GRANT ALL ON FUNCTION public.room_payment_refresh() TO service_role;


--
-- Name: FUNCTION rooms_after_rename(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.rooms_after_rename() TO anon;
GRANT ALL ON FUNCTION public.rooms_after_rename() TO authenticated;
GRANT ALL ON FUNCTION public.rooms_after_rename() TO service_role;


--
-- Name: FUNCTION rooms_before_change(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.rooms_before_change() TO anon;
GRANT ALL ON FUNCTION public.rooms_before_change() TO authenticated;
GRANT ALL ON FUNCTION public.rooms_before_change() TO service_role;


--
-- Name: TABLE app_settings; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.app_settings TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.app_settings TO authenticated;


--
-- Name: TABLE calendar_sync; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.calendar_sync TO service_role;


--
-- Name: TABLE channels; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.channels TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.channels TO authenticated;


--
-- Name: TABLE expenses; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.expenses TO service_role;
GRANT SELECT,INSERT,DELETE ON TABLE public.expenses TO authenticated;


--
-- Name: TABLE google_connection; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.google_connection TO service_role;


--
-- Name: TABLE platform_admins; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.platform_admins TO service_role;


--
-- Name: TABLE properties; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.properties TO service_role;
GRANT SELECT ON TABLE public.properties TO authenticated;


--
-- Name: COLUMN properties.tagline; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(tagline) ON TABLE public.properties TO authenticated;


--
-- Name: COLUMN properties.address; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(address) ON TABLE public.properties TO authenticated;


--
-- Name: COLUMN properties.phone; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(phone) ON TABLE public.properties TO authenticated;


--
-- Name: COLUMN properties.email; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(email) ON TABLE public.properties TO authenticated;


--
-- Name: COLUMN properties.map_url; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(map_url) ON TABLE public.properties TO authenticated;


--
-- Name: COLUMN properties.logo_url; Type: ACL; Schema: public; Owner: -
--

GRANT UPDATE(logo_url) ON TABLE public.properties TO authenticated;


--
-- Name: TABLE property_members; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.property_members TO service_role;
GRANT SELECT ON TABLE public.property_members TO authenticated;


--
-- Name: TABLE reservation_charges; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.reservation_charges TO service_role;
GRANT SELECT,INSERT,DELETE ON TABLE public.reservation_charges TO authenticated;


--
-- Name: TABLE reservation_drive_folders; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.reservation_drive_folders TO service_role;


--
-- Name: TABLE reservation_files; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.reservation_files TO service_role;
GRANT SELECT ON TABLE public.reservation_files TO authenticated;


--
-- Name: TABLE reservation_history; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.reservation_history TO service_role;
GRANT SELECT ON TABLE public.reservation_history TO authenticated;


--
-- Name: SEQUENCE reservation_history_id_seq; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON SEQUENCE public.reservation_history_id_seq TO anon;
GRANT ALL ON SEQUENCE public.reservation_history_id_seq TO authenticated;
GRANT ALL ON SEQUENCE public.reservation_history_id_seq TO service_role;


--
-- Name: TABLE reservation_misc_payments; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.reservation_misc_payments TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.reservation_misc_payments TO authenticated;


--
-- Name: TABLE reservations; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.reservations TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.reservations TO authenticated;


--
-- Name: TABLE rooms; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.rooms TO service_role;
GRANT SELECT,INSERT,DELETE,UPDATE ON TABLE public.rooms TO authenticated;


--
-- Name: TABLE todo_dismissals; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.todo_dismissals TO service_role;
GRANT SELECT,INSERT,DELETE ON TABLE public.todo_dismissals TO authenticated;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- PostgreSQL database dump complete
--



commit;
