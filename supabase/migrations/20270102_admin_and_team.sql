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
