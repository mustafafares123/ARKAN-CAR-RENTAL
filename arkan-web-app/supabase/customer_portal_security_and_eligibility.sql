-- ARKAN customer portal and private-document hardening.
-- Apply only after reviewing the matching application changes.
-- This migration is additive and does not delete customer or vehicle records.

-- The rental eligibility rule is strictly older than 24 years (25 years or older).
create or replace function public.assert_customer_eligible_for_rental(target_customer uuid, target_company uuid)
returns void
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  c public.customers%rowtype;
begin
  if target_customer is null then
    raise exception 'A customer must be linked to this rental';
  end if;

  select * into c
  from public.customers
  where id = target_customer and company_id = target_company;

  if c.id is null then
    raise exception 'Customer was not found in this company';
  end if;
  if c.date_of_birth is null or c.date_of_birth > (current_date - interval '25 years')::date then
    raise exception 'Rental rejected: customer must be older than 24 years';
  end if;
  if c.license_issue_date is null or c.license_issue_date >= (current_date - interval '2 years')::date then
    raise exception 'Rental rejected: driving licence must have been held for more than two full years';
  end if;
  if c.license_expiry_date is null or c.license_expiry_date < current_date
     or c.license_expiry_date <= c.license_issue_date then
    raise exception 'Rental rejected: driving licence is expired or invalid';
  end if;
  if nullif(btrim(coalesce(nullif(btrim(c.identity_no), ''), nullif(btrim(c.national_id), ''))), '') is null then
    raise exception 'Rental rejected: a valid identity number is required';
  end if;
  if nullif(btrim(c.license_number), '') is null then
    raise exception 'Rental rejected: a valid driving licence number is required';
  end if;
  if c.identity_front_path is null or c.identity_back_path is null then
    raise exception 'Rental rejected: both sides of the identity document are required';
  end if;
end;
$$;

-- Only the portal owner and authenticated customers should call this status function.
create or replace function public.customer_portal_can_book(target_company uuid)
returns boolean
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  linked_customer uuid;
begin
  select l.customer_id
    into linked_customer
  from public.customer_portal_links l
  where l.user_id = auth.uid()
    and l.company_id = target_company
    and l.status = 'approved'
  limit 1;

  if linked_customer is null then
    return false;
  end if;

  perform public.assert_customer_eligible_for_rental(linked_customer, target_company);
  return true;
exception
  when raise_exception then
    return false;
end;
$$;

create or replace function public.customer_portal_car_is_available(target_car uuid, target_company uuid)
returns boolean
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select exists (
    select 1
    from public.cars c
    where c.id = target_car
      and c.company_id = target_company
      and lower(coalesce(c.status, '')) in ('available', 'متاحة')
  );
$$;

revoke all on function public.assert_customer_eligible_for_rental(uuid, uuid) from public, anon, authenticated;
revoke all on function public.customer_portal_can_book(uuid) from public, anon;
revoke all on function public.customer_portal_car_is_available(uuid, uuid) from public, anon;
grant execute on function public.customer_portal_can_book(uuid) to authenticated;
grant execute on function public.customer_portal_car_is_available(uuid, uuid) to authenticated;

-- Approved in the link table is not enough: the linked customer must also pass
-- the same server-side age, identity and driving-licence checks used by rentals.
create or replace function public.customer_portal_my_status()
returns text
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select coalesce((
    select case
      when l.status = 'approved' and public.customer_portal_can_book(l.company_id) then 'approved'
      when l.status = 'approved' then 'pending'
      else l.status
    end
    from public.customer_portal_links l
    where l.user_id = auth.uid()
    order by l.created_at desc
    limit 1
  ), 'not_linked');
$$;
revoke all on function public.customer_portal_my_status() from public, anon;
grant execute on function public.customer_portal_my_status() to authenticated;

-- Preserve public browsing, but never return a plate number in the public catalog.
-- The legacy "latest owner" company selection remains a temporary single-portal fallback;
-- a public portal slug/configuration is still required for multi-company rollout.
create or replace function public.customer_portal_catalog()
returns table(
  id uuid, make text, model text, year integer, plate text, daily_rate numeric,
  currency text, status text, image_url text, color text, transmission text,
  fuel_type text, seats integer, company_id uuid, image_path text, gallery_paths text[]
)
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select
    c.id,
    coalesce(c.make, c.brand),
    c.model,
    c.year,
    null::text,
    coalesce(c.daily_rate, c.daily_price, 0),
    'ILS'::text,
    c.status,
    coalesce(c.image_url, ''),
    c.color,
    c.transmission,
    c.fuel_type,
    c.seats,
    c.company_id,
    c.image_path,
    coalesce(c.gallery_paths, array[]::text[])
  from public.cars c
  where c.company_id = (
    select m.company_id
    from public.company_members m
    where m.role = 'owner'
    order by m.created_at desc
    limit 1
  )
  and lower(coalesce(c.status, '')) in ('available', 'متاحة')
  order by c.created_at desc;
$$;
revoke all on function public.customer_portal_catalog() from public;
grant execute on function public.customer_portal_catalog() to anon, authenticated;

-- Replace the old INSERT policy, which allowed unapproved users to create booking requests.
drop policy if exists "Customers create own vehicle requests" on public.customer_portal_requests;
drop policy if exists "Customers create own eligible vehicle requests" on public.customer_portal_requests;
create policy "Customers create own eligible vehicle requests"
on public.customer_portal_requests
for insert
to authenticated
with check (
  user_id = auth.uid()
  and public.customer_portal_car_is_available(car_id, company_id)
  and (
    (
      request_type = 'inquiry'
      and start_date is null
      and end_date is null
    )
    or
    (
      request_type = 'booking'
      and start_date is not null
      and end_date is not null
      and end_date > start_date
      and public.customer_portal_can_book(company_id)
    )
  )
);

-- Remove company-wide SELECT policies from the private bucket. Vehicle gallery
-- access remains limited to the explicit car-gallery path policy.
drop policy if exists "ARKAN private read" on storage.objects;
drop policy if exists "ARKAN members read vehicle photos" on storage.objects;
drop policy if exists "ARKAN members read customer documents" on storage.objects;
drop policy if exists "ARKAN managers read customer documents" on storage.objects;

create policy "ARKAN managers read customer documents"
on storage.objects
for select
to authenticated
using (
  bucket_id = 'arkan-private'
  and (storage.foldername(name))[2] = 'customers'
  and public.has_company_role(
    ((storage.foldername(name))[1])::uuid,
    array['owner', 'admin', 'manager']::text[]
  )
);

-- Scope legacy vehicle write policies to the cars folder, not every private file.
drop policy if exists "ARKAN members update vehicle photos" on storage.objects;
create policy "ARKAN members update vehicle photos"
on storage.objects
for update
to authenticated
using (
  bucket_id = 'arkan-private'
  and (storage.foldername(name))[2] = 'cars'
  and public.is_company_member(((storage.foldername(name))[1])::uuid)
)
with check (
  bucket_id = 'arkan-private'
  and (storage.foldername(name))[2] = 'cars'
  and public.is_company_member(((storage.foldername(name))[1])::uuid)
);

drop policy if exists "ARKAN members upload vehicle photos" on storage.objects;
create policy "ARKAN members upload vehicle photos"
on storage.objects
for insert
to authenticated
with check (
  bucket_id = 'arkan-private'
  and (storage.foldername(name))[2] = 'cars'
  and public.is_company_member(((storage.foldername(name))[1])::uuid)
);

drop policy if exists "ARKAN managers delete vehicle photos" on storage.objects;
create policy "ARKAN managers delete vehicle photos"
on storage.objects
for delete
to authenticated
using (
  bucket_id = 'arkan-private'
  and (storage.foldername(name))[2] = 'cars'
  and public.has_company_role(
    ((storage.foldername(name))[1])::uuid,
    array['owner', 'admin', 'manager']::text[]
  )
);

notify pgrst, 'reload schema';
