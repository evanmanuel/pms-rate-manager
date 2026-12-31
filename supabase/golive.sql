begin;
-- Evansen PMS — many properties in one database, fully separated
-- Every request names one property (header "x-property-id"). The database checks that the signed-in
-- account belongs to it; rows of any other property are invisible and cannot be changed.
-- Safe on an empty database and on the existing single-property one (its rows move into "Evansen Co Living").

-- 1) Tables ------------------------------------------------------------------------------------
create table if not exists public.platform_admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);
alter table public.platform_admins enable row level security;   -- no policies: only the functions below read it

create table if not exists public.properties (
  id          uuid primary key default gen_random_uuid(),
  name        text not null check (length(btrim(name)) between 1 and 60),
  status      text not null default 'setup' check (status in ('setup','trial','active','grace','view_only','archived')),
  max_rooms   integer not null default 5 check (max_rooms between 1 and 500),
  timezone    text not null default 'Asia/Makassar' check (timezone in ('Asia/Jakarta','Asia/Makassar','Asia/Jayapura')),
  -- profile shown to guests
  tagline     text, address text, phone text, email text, map_url text, logo_url text,
  created_at  timestamptz not null default now()
);
alter table public.properties enable row level security;

create table if not exists public.property_members (
  property_id uuid not null references public.properties(id) on delete cascade,
  user_id     uuid not null references auth.users(id) on delete cascade,
  email       text not null,
  role        text not null check (role in ('owner','staff')),
  created_at  timestamptz not null default now(),
  primary key (property_id, user_id)
);
create index if not exists property_members_user_idx on public.property_members (user_id);
alter table public.property_members enable row level security;

-- 2) Who may do what ---------------------------------------------------------------------------
-- The property named in this request (null when missing or not a valid id)
create or replace function public.app_property_id() returns uuid
language plpgsql stable set search_path = public as $$
begin
  return (nullif(current_setting('request.headers', true), '')::json ->> 'x-property-id')::uuid;
exception when others then return null;
end $$;

create or replace function public.app_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from platform_admins where user_id = auth.uid());
$$;

-- 'admin' / 'owner' / 'staff' for the signed-in account at a property; null = no access
create or replace function public.app_role(p uuid) returns text
language sql stable security definer set search_path = public as $$
  select case when app_is_admin() and exists (select 1 from properties where id = p) then 'admin'
              else (select m.role from property_members m join properties x on x.id = m.property_id
                    where m.property_id = p and m.user_id = auth.uid()
                      and x.status <> 'archived'
                      and (x.status <> 'setup' or m.role = 'owner')) end;
$$;

create or replace function public.app_can_read() returns boolean
language sql stable security definer set search_path = public as $$
  select app_role(app_property_id()) is not null;
$$;
create or replace function public.app_can_write() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select case app_role(x.id) when 'admin' then x.status <> 'archived'
                                              else app_role(x.id) is not null and x.status in ('setup','trial','active','grace') end
                   from properties x where x.id = app_property_id()), false);
$$;
create or replace function public.app_manages() returns boolean   -- owner or Main Admin
language sql stable security definer set search_path = public as $$
  select coalesce(app_role(app_property_id()) in ('admin','owner'), false);
$$;
create or replace function public.app_today(p uuid default public.app_property_id()) returns date
language sql stable security definer set search_path = public as $$
  select (now() at time zone coalesce((select timezone from properties where id = p), 'Asia/Makassar'))::date;
$$;
revoke all on function public.app_is_admin(), public.app_role(uuid), public.app_can_read(), public.app_can_write(),
  public.app_manages(), public.app_property_id(), public.app_today(uuid) from public, anon;
grant execute on function public.app_is_admin(), public.app_role(uuid), public.app_can_read(), public.app_can_write(),
  public.app_manages(), public.app_property_id(), public.app_today(uuid) to authenticated, service_role;

-- 3) property_id on every table ------------------------------------------------------------------
do $$
declare t text; pid uuid; has_data boolean;
begin
  select exists (select 1 from rooms) or exists (select 1 from reservations) into has_data;
  if has_data and not exists (select 1 from properties) then
    insert into properties (name, status, max_rooms, address, phone, email, tagline, map_url)
    values ('Evansen Co Living', 'active', 15, 'Gang Palapa Jl. Nusa Dua, Ungasan, Badung, Bali 80361', '0877 7833 2828',
            'evansen.coliving@gmail.com', 'your safest haven after a long day', 'https://maps.app.goo.gl/JRCRdbyF3VHVRysS8');
  end if;
  select id into pid from properties order by created_at limit 1;
  if pid is null then delete from app_settings; delete from google_connection; end if;   -- brand-new database: nothing to keep

  -- structure change only: keep the change log, calendar and "cancelled is final" triggers quiet
  foreach t in array array['reservations','rooms','channels','expenses','app_settings','todo_dismissals','google_connection',
                           'reservation_misc_payments','reservation_charges','reservation_files','reservation_history','reservation_drive_folders'] loop
    execute format('alter table public.%I add column if not exists property_id uuid references public.properties(id) on delete cascade', t);
    execute format('alter table public.%I disable trigger user', t);
    execute format('update public.%I set property_id = $1 where property_id is null', t) using pid;
    execute format('alter table public.%I enable trigger user', t);
    execute format('alter table public.%I alter column property_id set not null', t);
  end loop;
  foreach t in array array['reservations','rooms','channels','expenses','app_settings','todo_dismissals'] loop
    execute format('alter table public.%I alter column property_id set default public.app_property_id()', t);
  end loop;
end $$;

alter table public.app_settings      drop constraint app_settings_pkey,      add primary key (property_id, key);
alter table public.todo_dismissals   drop constraint todo_dismissals_pkey,   add primary key (property_id, key);
alter table public.google_connection drop constraint google_connection_pkey, drop constraint google_connection_id_check, drop column id, add primary key (property_id);
create index if not exists reservations_property_idx on public.reservations (property_id, arrival_date);
create index if not exists expenses_property_idx     on public.expenses (property_id, spent_on);
create index if not exists misc_payments_property_idx on public.reservation_misc_payments (property_id, paid_on);
create index if not exists charges_property_idx      on public.reservation_charges (property_id, charged_on);
create index if not exists files_property_idx        on public.reservation_files (property_id);
create index if not exists history_property_idx      on public.reservation_history (property_id);
create unique index if not exists rooms_property_name_idx    on public.rooms (property_id, lower(name));
create unique index if not exists channels_property_name_idx on public.channels (property_id, lower(name));

alter table public.expenses                  alter column spent_on   set default public.app_today();
alter table public.reservation_misc_payments alter column paid_on    set default public.app_today();
alter table public.reservation_charges       alter column charged_on set default public.app_today();

-- A row can never move to another property
create or replace function public.property_fixed() returns trigger
language plpgsql set search_path = public as $$
begin new.property_id := old.property_id; return new; end $$;

-- Payments, charges, files, history: the property always comes from the booking, never from the sender
create or replace function public.property_from_booking() returns trigger
language plpgsql security definer set search_path = public as $$
declare pid uuid;
begin
  select property_id into pid from reservations where id = new.reservation_id;
  if pid is null or (auth.uid() is not null and pid is distinct from app_property_id()) then
    raise exception 'Reservation not found.';
  end if;
  new.property_id := pid;
  return new;
end $$;

do $$ declare t text; begin
  foreach t in array array['reservations','rooms','channels','expenses','app_settings','todo_dismissals','google_connection'] loop
    execute format('drop trigger if exists aa_property on public.%I', t);
    execute format('create trigger aa_property before update on public.%I for each row execute function public.property_fixed()', t);
  end loop;
  foreach t in array array['reservation_misc_payments','reservation_charges','reservation_files','reservation_history','reservation_drive_folders'] loop
    execute format('drop trigger if exists aa_property on public.%I', t);
    execute format('create trigger aa_property before insert or update on public.%I for each row execute function public.property_from_booking()', t);
  end loop;
end $$;

-- 4) Access rules --------------------------------------------------------------------------------
do $$ declare r record; begin
  for r in select tablename, policyname from pg_policies where schemaname = 'public' loop
    execute format('drop policy %I on public.%I', r.policyname, r.tablename);
  end loop;
end $$;

create policy "See own properties" on public.properties for select to authenticated using (public.app_role(id) is not null);
create policy "Owner edits profile" on public.properties for update to authenticated
  using (id = (select public.app_property_id()) and (select public.app_manages()) and (select public.app_can_write()))
  with check (id = (select public.app_property_id()));
revoke insert, update, delete on public.properties from anon, authenticated;
grant update (tagline, address, phone, email, map_url, logo_url) on public.properties to authenticated;

create policy "See members" on public.property_members for select to authenticated
  using (user_id = (select auth.uid()) or (select public.app_is_admin())
         or (property_id = (select public.app_property_id()) and (select public.app_manages())));
revoke insert, update, delete on public.property_members, public.platform_admins from anon, authenticated;

do $$ declare t text; mine text := 'property_id = (select public.app_property_id())'; begin
  -- readable by everyone at the property
  foreach t in array array['reservations','rooms','channels','todo_dismissals','reservation_misc_payments','reservation_charges','reservation_files','reservation_history'] loop
    execute format('create policy "Read" on public.%I for select to authenticated using (%s and (select public.app_can_read()))', t, mine);
  end loop;
  -- daily work: owner and staff
  foreach t in array array['reservations','todo_dismissals','reservation_misc_payments','reservation_charges'] loop
    execute format('create policy "Add" on public.%I for insert to authenticated with check (%s and (select public.app_can_write()))', t, mine);
  end loop;
  foreach t in array array['todo_dismissals','reservation_misc_payments','reservation_charges'] loop
    execute format('create policy "Remove" on public.%I for delete to authenticated using (%s and (select public.app_can_write()))', t, mine);
  end loop;
  execute format('create policy "Edit" on public.reservations for update to authenticated using (%1$s and (select public.app_can_write())) with check (%1$s)', mine);
  execute format('create policy "Main Admin removes" on public.reservations for delete to authenticated using (%s and (select public.app_is_admin()))', mine);
  -- owner and Main Admin only
  foreach t in array array['rooms','channels'] loop
    execute format('create policy "Manage" on public.%I for all to authenticated using (%2$s and (select public.app_manages()) and (select public.app_can_write())) with check (%2$s and (select public.app_manages()) and (select public.app_can_write()))', t, mine);
  end loop;
  execute format('create policy "Finance reads" on public.expenses for select to authenticated using (%s and (select public.app_manages()))', mine);
  execute format('create policy "Finance adds" on public.expenses for insert to authenticated with check (%s and (select public.app_manages()) and (select public.app_can_write()))', mine);
  execute format('create policy "Finance removes" on public.expenses for delete to authenticated using (%s and (select public.app_manages()) and (select public.app_can_write()))', mine);
  execute format('create policy "Finance marks OTA payouts" on public.reservation_misc_payments for update to authenticated using (%1$s and (select public.app_manages()) and (select public.app_can_write())) with check (%1$s)', mine);
  -- settings: everyone at the property reads the bank details (printed on invoices); backup info is for the Main Admin
  execute format('create policy "Read" on public.app_settings for select to authenticated using (%s and (select public.app_can_read()) and (key <> ''backup'' or (select public.app_is_admin())))', mine);
  execute format('create policy "Add" on public.app_settings for insert to authenticated with check (%s and (select public.app_manages()) and (select public.app_can_write()) and key <> ''backup'')', mine);
  execute format('create policy "Edit" on public.app_settings for update to authenticated using (%1$s and (select public.app_manages()) and (select public.app_can_write()) and key <> ''backup'') with check (%1$s and key <> ''backup'')', mine);
end $$;
-- google_connection, reservation_drive_folders, calendar_sync, platform_admins: no policies, server only.

-- 5) Existing rules, now per property --------------------------------------------------------------
alter function public.deposit_held(uuid) security invoker;   -- was readable for any booking id

create or replace function public.rooms_before_change() returns trigger
language plpgsql set search_path = public as $$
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

create or replace function public.rooms_after_rename() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.name is distinct from old.name then
    perform set_config('app.room_rename', 'on', true);
    update reservations set room_name = new.name where property_id = new.property_id and room_name = old.name;
    perform set_config('app.room_rename', 'off', true);
  end if;
  return new;
end $$;

-- Cancelling: today's date in the property's own time zone
CREATE OR REPLACE FUNCTION public.cancel_with_misc(p_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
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
end $function$;

-- Change log: nothing to log when the whole booking is being deleted
CREATE OR REPLACE FUNCTION public.charge_log()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
end $function$;

-- Change log: nothing to log when the whole booking is being deleted
CREATE OR REPLACE FUNCTION public.misc_payment_log()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
end $function$;

-- Daily no-show: each property by its own local date
CREATE OR REPLACE FUNCTION public.mark_no_shows()
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
end $function$;

-- Google Calendar: each property's own connection. The function address is a setting, so a test copy never calls the live one.
alter table public.calendar_sync add column if not exists function_url text;
drop function public.cal_sync_notify(uuid);
create function public.cal_sync_notify(rid uuid, pid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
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
revoke all on function public.cal_sync_notify(uuid, uuid) from public, anon, authenticated;
CREATE OR REPLACE FUNCTION public.cal_sync_trg()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
end $function$;

-- Booking numbers only have to be unique within a property
alter table public.reservations drop constraint if exists reservations_confirmation_number_key;
create unique index if not exists reservations_property_number_idx on public.reservations (property_id, confirmation_number);

-- 6) Table permissions (row rules above still decide which rows) -----------------------------------
revoke all on all tables in schema public from anon, authenticated;
grant select on public.properties, public.property_members, public.reservations, public.rooms, public.channels, public.expenses,
  public.app_settings, public.todo_dismissals, public.reservation_misc_payments, public.reservation_charges,
  public.reservation_files, public.reservation_history to authenticated;
grant update (tagline, address, phone, email, map_url, logo_url) on public.properties to authenticated;
grant insert, update, delete on public.reservations, public.rooms, public.channels, public.app_settings to authenticated;
grant insert, delete on public.expenses, public.todo_dismissals, public.reservation_charges to authenticated;
grant insert, update, delete on public.reservation_misc_payments to authenticated;
grant all on all tables in schema public to service_role;
revoke all on function public.deposit_held(uuid), public.cancel_with_misc(uuid) from public, anon;
grant execute on function public.deposit_held(uuid), public.cancel_with_misc(uuid) to authenticated, service_role;

-- 7) The Main Admin
insert into public.platform_admins (user_id) select id from auth.users where lower(email) = 'evansen.coliving@gmail.com' on conflict do nothing;
-- Evansen PMS — Admin page (properties) and Team (people at a property)

-- Main Admin: create (p_id null) or change a property
create or replace function public.admin_save_property(p_id uuid, p_name text, p_max_rooms integer, p_timezone text, p_status text)
returns uuid language plpgsql security definer set search_path = public as $$
declare pid uuid := p_id; used integer;
begin
  if not app_is_admin() then raise exception 'Only the Main Admin can manage properties.'; end if;
  if exists (select 1 from properties where lower(name) = lower(btrim(p_name)) and id is distinct from p_id) then
    raise exception 'A property named "%" already exists.', btrim(p_name);
  end if;
  if pid is null then
    insert into properties (name, max_rooms, timezone, status) values (btrim(p_name), p_max_rooms, p_timezone, coalesce(p_status, 'setup')) returning id into pid;
    insert into channels (property_id, name) select pid, unnest(array['Direct', 'Booking.com', 'Expedia', 'Airbnb']);
  else
    select count(*) into used from rooms where property_id = pid;
    if p_max_rooms < used then raise exception 'This property already has % rooms. The limit cannot be lower.', used; end if;
    update properties set name = btrim(p_name), max_rooms = p_max_rooms, timezone = p_timezone, status = p_status where id = pid;
    if not found then raise exception 'Property not found.'; end if;
  end if;
  return pid;
end $$;

-- Main Admin: every property at a glance
create or replace function public.admin_property_overview()
returns table (id uuid, name text, status text, max_rooms integer, timezone text, created_at timestamptz,
               rooms bigint, owners text, last_activity timestamptz, last_backup timestamptz)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.status, p.max_rooms, p.timezone, p.created_at,
         (select count(*) from rooms r where r.property_id = p.id),
         (select string_agg(m.email, ', ' order by m.created_at) from property_members m where m.property_id = p.id and m.role = 'owner'),
         (select max(h.changed_at) from reservation_history h where h.property_id = p.id),
         (select (s.value -> 'database' ->> 'at')::timestamptz from app_settings s where s.property_id = p.id and s.key = 'backup')
  from properties p where app_is_admin() order by lower(p.name);
$$;

-- Owner / Main Admin: people at the open property. "shared" = the login is also used at another property.
create or replace function public.team_list()
returns table (user_id uuid, email text, role text, created_at timestamptz, last_sign_in_at timestamptz, shared boolean)
language sql stable security definer set search_path = public as $$
  select m.user_id, m.email, m.role, m.created_at, u.last_sign_in_at,
         exists (select 1 from property_members o where o.user_id = m.user_id and o.property_id <> m.property_id)
  from property_members m join auth.users u on u.id = m.user_id
  where m.property_id = app_property_id() and app_manages()
  order by m.role, lower(m.email);
$$;

-- Server only (admin-users function): is there already a login with this email?
create or replace function public.find_login(p_email text) returns uuid
language sql stable security definer set search_path = public as $$
  select id from auth.users where lower(email) = lower(btrim(p_email)) limit 1;
$$;

revoke all on function public.admin_save_property(uuid, text, integer, text, text), public.admin_property_overview(), public.team_list(), public.find_login(text) from public, anon, authenticated;
grant execute on function public.admin_save_property(uuid, text, integer, text, text), public.admin_property_overview(), public.team_list() to authenticated;
grant execute on function public.find_login(text) to service_role;
-- Property profile: what guests see on invoices, emails and WhatsApp

alter table public.properties add column if not exists arrival_info text;   -- one line per item, shown in the confirmation email
alter table public.properties
  add constraint properties_profile_lengths check (
    length(coalesce(tagline, '')) <= 80 and length(coalesce(address, '')) <= 200 and length(coalesce(phone, '')) <= 25
    and length(coalesce(email, '')) <= 120 and length(coalesce(map_url, '')) <= 500 and length(coalesce(logo_url, '')) <= 500
    and length(coalesce(arrival_info, '')) <= 800),
  add constraint properties_email_check check (email is null or email ~ '^[^\s@<>"]+@[^\s@<>"]+\.[^\s@<>"]+$'),
  add constraint properties_phone_check check (phone is null or phone ~ '^[0-9+() -]{8,25}$'),
  add constraint properties_map_check   check (map_url is null or map_url ~ '^https://[^\s"<>]+$'),
  add constraint properties_logo_check  check (logo_url is null or logo_url ~ '^https://[^\s"<>]+$');   -- links go into guest emails: web addresses only
grant update (arrival_info) on public.properties to authenticated;

update public.properties set
  logo_url = coalesce(logo_url, 'https://evanmanuel.github.io/pms-rate-manager/email-logo.png'),
  arrival_info = coalesce(arrival_info, 'High-speed Wi-Fi: Complimentary fiber internet is active throughout all rooms and shared workspaces.')
where name = 'Evansen Co Living' and address is not null;

-- Logos: public pictures (guests' mail apps must load them), small PNG only, one folder per property
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('logos', 'logos', true, 524288, array['image/png']) on conflict (id) do nothing;

create or replace function public.app_can_edit_logo(object_name text) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare pid uuid;
begin
  begin pid := split_part(object_name, '/', 1)::uuid; exception when others then return false; end;
  return coalesce(app_role(pid) in ('admin', 'owner'), false)
     and exists (select 1 from properties where id = pid and status not in ('view_only', 'archived'));
end $$;
revoke all on function public.app_can_edit_logo(text) from public, anon;
grant execute on function public.app_can_edit_logo(text) to authenticated;

create policy "Logos: owner sees"    on storage.objects for select to authenticated using (bucket_id = 'logos' and public.app_can_edit_logo(name));
create policy "Logos: owner adds"    on storage.objects for insert to authenticated with check (bucket_id = 'logos' and public.app_can_edit_logo(name));
create policy "Logos: owner removes" on storage.objects for delete to authenticated using (bucket_id = 'logos' and public.app_can_edit_logo(name));
-- One Google account per property: documents, emails, calendar and backup

alter table public.google_connection
  add column if not exists cal_last_sync_at timestamptz,
  add column if not exists cal_last_error   text;
-- The same Google account can't serve two properties (their files and bookings would mix)
create unique index if not exists google_connection_email_idx on public.google_connection (lower(email)) where refresh_token is not null;

insert into public.calendar_sync (id) values (1) on conflict (id) do nothing;
alter table public.calendar_sync drop column if exists last_sync_at, drop column if exists last_error;

-- A property can only leave Setup once its Google account is connected
create or replace function public.property_needs_google() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if old.status = 'setup' and new.status not in ('setup', 'archived')
     and not exists (select 1 from google_connection where property_id = new.id and refresh_token is not null) then
    raise exception 'Connect this property''s Google account first (open the property, then Settings).';
  end if;
  return new;
end $$;
drop trigger if exists property_needs_google on public.properties;
create trigger property_needs_google before update of status on public.properties for each row execute function public.property_needs_google();
revoke all on function public.property_needs_google() from public, anon, authenticated;

create or replace function public.admin_save_property(p_id uuid, p_name text, p_max_rooms integer, p_timezone text, p_status text)
returns uuid language plpgsql security definer set search_path = public as $$
declare pid uuid := p_id; used integer;
begin
  if not app_is_admin() then raise exception 'Only the Main Admin can manage properties.'; end if;
  if exists (select 1 from properties where lower(name) = lower(btrim(p_name)) and id is distinct from p_id) then
    raise exception 'A property named "%" already exists.', btrim(p_name);
  end if;
  if pid is null then   -- a new property always starts in Setup
    insert into properties (name, max_rooms, timezone, status) values (btrim(p_name), p_max_rooms, p_timezone, 'setup') returning id into pid;
    insert into channels (property_id, name) select pid, unnest(array['Direct', 'Booking.com', 'Expedia', 'Airbnb']);
  else
    select count(*) into used from rooms where property_id = pid;
    if p_max_rooms < used then raise exception 'This property already has % rooms. The limit cannot be lower.', used; end if;
    update properties set name = btrim(p_name), max_rooms = p_max_rooms, timezone = p_timezone, status = p_status where id = pid;
    if not found then raise exception 'Property not found.'; end if;
  end if;
  return pid;
end $$;

drop function if exists public.admin_property_overview();
create function public.admin_property_overview()
returns table (id uuid, name text, status text, max_rooms integer, timezone text, created_at timestamptz,
               rooms bigint, owners text, last_activity timestamptz, last_backup timestamptz, google text)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.status, p.max_rooms, p.timezone, p.created_at,
         (select count(*) from rooms r where r.property_id = p.id),
         (select string_agg(m.email, ', ' order by m.created_at) from property_members m where m.property_id = p.id and m.role = 'owner'),
         (select max(h.changed_at) from reservation_history h where h.property_id = p.id),
         (select (s.value -> 'database' ->> 'at')::timestamptz from app_settings s where s.property_id = p.id and s.key = 'backup'),
         (select g.email from google_connection g where g.property_id = p.id and g.refresh_token is not null)
  from properties p where app_is_admin() order by lower(p.name);
$$;
revoke all on function public.admin_property_overview() from public, anon;
grant execute on function public.admin_property_overview() to authenticated;
-- Trial, monthly payments and what happens when a property does not pay.
-- Nothing changes by itself: the Admin page suggests the next step and the Main Admin decides.

create table if not exists public.property_plans (
  property_id   uuid primary key references public.properties(id) on delete cascade,
  trial_ends    date,
  paid_until    date,
  monthly_price numeric check (monthly_price is null or monthly_price >= 0),
  archived_at   timestamptz
);
create table if not exists public.property_payments (
  id          uuid primary key default gen_random_uuid(),
  property_id uuid not null references public.properties(id) on delete cascade,
  paid_on     date not null,
  amount      numeric not null check (amount > 0),
  months      integer not null check (months between 1 and 24),
  notes       text check (length(coalesce(notes, '')) <= 200),
  created_by  text default (auth.jwt() ->> 'email'),
  created_at  timestamptz not null default now()
);
create index if not exists property_payments_idx on public.property_payments (property_id, paid_on desc);
insert into public.property_plans (property_id) select id from public.properties on conflict do nothing;

alter table public.property_plans enable row level security;
alter table public.property_payments enable row level security;
revoke all on public.property_plans, public.property_payments from anon, authenticated;
grant select on public.property_plans, public.property_payments to authenticated;
grant all on public.property_plans, public.property_payments to service_role;
drop policy if exists "Owner sees plan" on public.property_plans;
create policy "Owner sees plan" on public.property_plans for select to authenticated
  using (property_id = (select public.app_property_id()) and (select public.app_manages()));
drop policy if exists "Owner sees payments" on public.property_payments;
create policy "Owner sees payments" on public.property_payments for select to authenticated
  using (property_id = (select public.app_property_id()) and (select public.app_manages()));
-- changes only through the functions below

drop function if exists public.admin_save_property(uuid, text, integer, text, text);
create or replace function public.admin_save_property(p_id uuid, p_name text, p_max_rooms integer, p_timezone text, p_status text,
  p_trial_ends date default null, p_paid_until date default null, p_monthly_price numeric default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare pid uuid := p_id; used integer; was text; t_end date := p_trial_ends;
begin
  if not app_is_admin() then raise exception 'Only the Main Admin can manage properties.'; end if;
  if exists (select 1 from properties where lower(name) = lower(btrim(p_name)) and id is distinct from p_id) then
    raise exception 'A property named "%" already exists.', btrim(p_name);
  end if;
  if pid is null then   -- a new property always starts in Setup
    insert into properties (name, max_rooms, timezone, status) values (btrim(p_name), p_max_rooms, p_timezone, 'setup') returning id into pid;
    insert into channels (property_id, name) select pid, unnest(array['Direct', 'Booking.com', 'Expedia', 'Airbnb']);
    insert into property_plans (property_id, monthly_price) values (pid, p_monthly_price);
    return pid;
  end if;
  select status into was from properties where id = pid for update;
  if not found then raise exception 'Property not found.'; end if;
  select count(*) into used from rooms where property_id = pid;
  if p_max_rooms < used then raise exception 'This property already has % rooms. The limit cannot be lower.', used; end if;
  update properties set name = btrim(p_name), max_rooms = p_max_rooms, timezone = p_timezone, status = p_status where id = pid;
  if p_status = 'trial' and was <> 'trial' and t_end is null then   -- the 1-month trial starts the day it is switched on
    t_end := (app_today(pid) + interval '1 month')::date;
  end if;
  insert into property_plans (property_id) values (pid) on conflict do nothing;
  update property_plans set trial_ends = t_end, paid_until = p_paid_until, monthly_price = p_monthly_price,
    archived_at = case when p_status <> 'archived' then null when was <> 'archived' then now() else archived_at end
  where property_id = pid;
  return pid;
end $$;

-- A payment adds its months after the last covered day and makes the property Active
create or replace function public.admin_add_payment(p_property uuid, p_paid_on date, p_amount numeric, p_months integer, p_notes text)
returns date language plpgsql security definer set search_path = public as $$
declare pl property_plans; until date;
begin
  if not app_is_admin() then raise exception 'Only the Main Admin can record payments.'; end if;
  select * into pl from property_plans where property_id = p_property for update;
  if not found then raise exception 'Property not found.'; end if;
  if p_paid_on is null or p_paid_on > app_today(p_property) then raise exception 'The payment date cannot be in the future.'; end if;
  insert into property_payments (property_id, paid_on, amount, months, notes) values (p_property, p_paid_on, p_amount, p_months, nullif(btrim(p_notes), ''));
  until := (coalesce(greatest(pl.paid_until, pl.trial_ends), p_paid_on) + make_interval(months => p_months))::date;
  update property_plans set paid_until = until, archived_at = null where property_id = p_property;
  update properties set status = 'active' where id = p_property and status <> 'active';
  return until;
end $$;

create or replace function public.admin_payments(p_property uuid)
returns setof public.property_payments language sql stable security definer set search_path = public as $$
  select * from property_payments where property_id = p_property and app_is_admin() order by paid_on desc, created_at desc;
$$;

-- For a payment entered by mistake: removes it and takes its months off again
create or replace function public.admin_remove_payment(p_id uuid) returns date
language plpgsql security definer set search_path = public as $$
declare x property_payments; until date;
begin
  if not app_is_admin() then raise exception 'Only the Main Admin can change payments.'; end if;
  delete from property_payments where id = p_id returning * into x;
  if not found then raise exception 'Payment not found.'; end if;
  update property_plans set paid_until = (paid_until - make_interval(months => x.months))::date where property_id = x.property_id returning paid_until into until;
  return until;
end $$;

drop function if exists public.admin_property_overview();
create function public.admin_property_overview()
returns table (id uuid, name text, status text, max_rooms integer, timezone text, created_at timestamptz,
               rooms bigint, owners text, last_activity timestamptz, last_backup timestamptz, google text,
               trial_ends date, paid_until date, monthly_price numeric, archived_at timestamptz, today date)
language sql stable security definer set search_path = public as $$
  select p.id, p.name, p.status, p.max_rooms, p.timezone, p.created_at,
         (select count(*) from rooms r where r.property_id = p.id),
         (select string_agg(m.email, ', ' order by m.created_at) from property_members m where m.property_id = p.id and m.role = 'owner'),
         (select max(h.changed_at) from reservation_history h where h.property_id = p.id),
         (select (s.value -> 'database' ->> 'at')::timestamptz from app_settings s where s.property_id = p.id and s.key = 'backup'),
         (select g.email from google_connection g where g.property_id = p.id and g.refresh_token is not null),
         pl.trial_ends, pl.paid_until, pl.monthly_price, pl.archived_at, app_today(p.id)
  from properties p left join property_plans pl on pl.property_id = p.id where app_is_admin() order by lower(p.name);
$$;

revoke all on function public.admin_save_property(uuid, text, integer, text, text, date, date, numeric), public.admin_add_payment(uuid, date, numeric, integer, text),
  public.admin_payments(uuid), public.admin_remove_payment(uuid), public.admin_property_overview() from public, anon;
grant execute on function public.admin_save_property(uuid, text, integer, text, text, date, date, numeric), public.admin_add_payment(uuid, date, numeric, integer, text),
  public.admin_payments(uuid), public.admin_remove_payment(uuid), public.admin_property_overview() to authenticated;
update public.calendar_sync set function_url = 'https://qhyrdlaeeruyireocfbl.supabase.co/functions/v1/google' where id = 1;
commit;
