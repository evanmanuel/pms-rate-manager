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
