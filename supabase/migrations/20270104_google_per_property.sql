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
