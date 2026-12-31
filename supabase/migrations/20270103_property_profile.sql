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
