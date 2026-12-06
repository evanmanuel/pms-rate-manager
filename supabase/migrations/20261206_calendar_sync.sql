-- Evansen Co Living PMS — Google Calendar sync ("Evansen Bookings")
-- Whenever a booking, its payments, charges, passport file or confirmation email changes,
-- the database asks the "google" Edge Function to update that booking's calendar events.
-- Run once in Supabase SQL Editor. Safe to re-run.

create extension if not exists pg_net with schema extensions;

alter table public.google_connection add column if not exists calendar_id text;

-- Private settings for the sync: the shared key the Edge Function checks, and the last result.
-- RLS on with NO policies: the website can never read the key.
create table if not exists public.calendar_sync (
  id           int primary key default 1 check (id = 1),
  secret       text not null default replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''),
  last_sync_at timestamptz,
  last_error   text
);
alter table public.calendar_sync enable row level security;
insert into public.calendar_sync (id) values (1) on conflict (id) do nothing;

-- Queue one booking for a calendar update (sent after the change is saved; nothing is sent if it rolls back)
create or replace function public.cal_sync_notify(rid uuid) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare s text;
begin
  if rid is null then return; end if;
  if not exists (select 1 from google_connection where id = 1 and calendar_id is not null and refresh_token is not null) then
    return;   -- calendar not turned on yet
  end if;
  select secret into s from calendar_sync where id = 1;
  perform net.http_post(
    url     := 'https://qhyrdlaeeruyireocfbl.supabase.co/functions/v1/google',
    body    := jsonb_build_object('action', 'cal-sync', 'reservation_id', rid),
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cal-sync', s));
end $$;
revoke all on function public.cal_sync_notify(uuid) from public, anon, authenticated;

create or replace function public.cal_sync_trg() returns trigger
language plpgsql security definer set search_path = public as $$
declare rid uuid;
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
  perform cal_sync_notify(rid);
  return null;
end $$;

drop trigger if exists cal_sync on public.reservations;
create trigger cal_sync after insert or update or delete on public.reservations
  for each row execute function public.cal_sync_trg();
drop trigger if exists cal_sync on public.reservation_misc_payments;
create trigger cal_sync after insert or update or delete on public.reservation_misc_payments
  for each row execute function public.cal_sync_trg();
drop trigger if exists cal_sync on public.reservation_charges;
create trigger cal_sync after insert or update or delete on public.reservation_charges
  for each row execute function public.cal_sync_trg();
drop trigger if exists cal_sync on public.reservation_files;
create trigger cal_sync after insert or delete on public.reservation_files
  for each row execute function public.cal_sync_trg();
drop trigger if exists cal_sync on public.reservation_history;
create trigger cal_sync after insert on public.reservation_history
  for each row execute function public.cal_sync_trg();
