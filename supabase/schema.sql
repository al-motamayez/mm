-- One-time Supabase setup for the factory application.
-- Run this complete file in the Supabase SQL Editor; do not disable RLS.
-- A legacy public.users.password column is removed; non-secret profile fields
-- are retained in a private archive and matched Auth profiles are migrated.

do $$
begin
  if to_regclass('public.users') is not null
    and exists (
      select 1
      from information_schema.columns
      where table_schema = 'public'
        and table_name = 'users'
        and column_name = 'password'
    ) then
    if to_regclass('public.users_legacy_profiles') is not null then
      raise exception 'Both public.users with a plaintext password and public.users_legacy_profiles exist. Review the existing archive before retrying setup.';
    end if;

    execute 'alter table public.users rename to users_legacy_profiles';
    execute 'alter table public.users_legacy_profiles drop column password';
    execute 'alter table public.users_legacy_profiles enable row level security';
    execute 'revoke all on table public.users_legacy_profiles from public, anon, authenticated';
  end if;
end;
$$;

create table if not exists public.users (
  id uuid primary key references auth.users (id) on delete cascade,
  name text not null,
  username text not null,
  role text check (role in ('admin', 'client', 'worker', 'cutting', 'sewing')),
  status text not null default 'pending' check (status in ('pending', 'active')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint users_name_not_blank check (length(trim(name)) > 0),
  constraint users_username_format check (username ~ '^[A-Za-z0-9._-]{3,30}$')
);

alter table public.users add column if not exists phone text;
alter table public.users add column if not exists email text;
alter table public.users
  add column if not exists registration_name text not null default '',
  add column if not exists registration_phone text not null default '';

alter table public.users drop constraint if exists users_status_check;
alter table public.users add constraint users_status_check
  check (status in ('pending', 'active', 'suspended'));

-- Move profiles that can be linked safely to an existing Supabase Auth user.
-- Unmatched profiles remain in the private archive without their old password.
do $$
begin
  if to_regclass('public.users_legacy_profiles') is not null then
    execute $migration$
      insert into public.users (id, name, username, role, status, created_at)
      select distinct on (lower(trim(legacy.username)))
        auth_user.id,
        coalesce(nullif(trim(legacy.name), ''), trim(legacy.username)),
        trim(legacy.username),
        case lower(trim(legacy.role))
          when 'admin' then 'admin'
          when 'client' then 'client'
          when 'worker' then 'worker'
          when 'cutting' then 'cutting'
          when 'sewing' then 'sewing'
          else null
        end,
        case
          when lower(trim(legacy.role)) in ('admin', 'client', 'worker', 'cutting', 'sewing') then 'active'
          else 'pending'
        end,
        coalesce(legacy.created_at, now())
      from public.users_legacy_profiles as legacy
      join lateral (
        select candidate.id
        from auth.users as candidate
        where lower(candidate.email) =
          case
            when lower(trim(legacy.username)) = 'zero0' then 'mohamed01007033454@gmail.com'
            else lower(trim(legacy.username)) || '@accounts.al-motamayez.invalid'
          end
          or (
            lower(trim(legacy.username)) = 'zero0'
            and lower(candidate.email) = 'zero0@accounts.al-motamayez.invalid'
          )
        order by case
          when lower(candidate.email) = 'mohamed01007033454@gmail.com' then 0
          else 1
        end
        limit 1
      ) as auth_user on true
      where trim(legacy.username) ~ '^[A-Za-z0-9._-]{3,30}$'
      order by lower(trim(legacy.username)),
        case when lower(trim(legacy.role)) = 'admin' then 0 else 1 end,
        legacy.created_at nulls last
      on conflict do nothing
    $migration$;
  end if;
end;
$$;

create unique index if not exists users_username_lower_unique
  on public.users (lower(username));

create or replace function public.is_active_factory_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.users
    where id = auth.uid()
      and role = 'admin'
      and status = 'active'
  );
$$;

create or replace function public.ensure_factory_admin_profile()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  auth_email text;
begin
  select lower(trim(auth_user.email))
    into auth_email
  from auth.users as auth_user
  where auth_user.id = auth.uid()
    and auth_user.email_confirmed_at is not null;

  if auth_email is distinct from 'mohamed01007033454@gmail.com' then
    raise exception 'Only the verified factory administrator may initialize this profile.';
  end if;

  insert into public.users (id, name, username, email, role, status)
  values (auth.uid(), 'ZERO0', 'ZERO0', auth_email, 'admin', 'active')
  on conflict (id) do update
  set name = excluded.name,
      username = excluded.username,
      email = excluded.email,
      role = excluded.role,
      status = excluded.status,
      updated_at = now();
end;
$$;

create table if not exists public.factory_clients (
  id uuid primary key default gen_random_uuid(),
  user_id uuid unique references auth.users (id) on delete set null,
  name text not null check (length(trim(name)) > 0),
  brand_name text not null default '',
  code_letter text not null default '',
  client_number text not null default '',
  phone text not null default '',
  cash_phone text not null default '',
  instagram text not null default '',
  whatsapp text not null default '',
  notes text not null default '',
  account_period_started_at timestamptz,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.factory_model_catalog (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.factory_clients (id) on delete restrict,
  model_name text not null check (length(trim(model_name)) between 1 and 160),
  client_model_code text not null default '',
  model_serial bigint,
  factory_model_code text not null unique,
  model_image_url text not null default '',
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  archived_at timestamptz
);
alter table public.factory_model_catalog
  add column if not exists model_serial bigint,
  add column if not exists archived_at timestamptz;
create index if not exists factory_model_catalog_customer_created_idx
  on public.factory_model_catalog (customer_id, created_at desc);

create sequence if not exists public.factory_model_serial_seq;

create or replace function public.next_factory_model_serial(requested_customer_id uuid)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  allocated_serial bigint;
begin
  if requested_customer_id is null then
    raise exception 'A customer is required to generate a model code.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));
  allocated_serial := nextval('public.factory_model_serial_seq');

  return allocated_serial;
end;
$$;

create or replace function public.admin_create_factory_model(
  requested_model_id uuid,
  requested_customer_id uuid,
  requested_model_name text,
  requested_client_model_code text,
  requested_model_image_url text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  created_model_id uuid;
  model_code text;
  model_serial bigint;
  customer_letter text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can register factory models.';
  end if;
  if requested_model_id is null
     or requested_customer_id is null
     or length(trim(coalesce(requested_model_name, ''))) not between 1 and 160
     or length(trim(coalesce(requested_client_model_code, ''))) > 100
     or length(trim(coalesce(requested_model_image_url, ''))) not between 1 and 2000 then
    raise exception 'A valid client, model name, and image are required to register a model.';
  end if;
  select code_letter into customer_letter
  from public.factory_clients
  where id = requested_customer_id
  for key share;
  if not found then
    raise exception 'The selected factory client does not exist.';
  end if;

  model_serial := public.next_factory_model_serial(requested_customer_id);
  model_code := concat(customer_letter, '-', model_serial);
  insert into public.factory_model_catalog (
    id, customer_id, model_name, client_model_code, model_serial, factory_model_code, model_image_url, created_by
  ) values (
    requested_model_id, requested_customer_id, trim(requested_model_name), trim(coalesce(requested_client_model_code, '')),
    model_serial, model_code, trim(coalesce(requested_model_image_url, '')), auth.uid()
  ) returning id into created_model_id;

  return created_model_id;
end;
$$;

create table if not exists public.factory_client_model_requests (
  id uuid primary key default gen_random_uuid(),
  client_id uuid not null references public.factory_clients (id) on delete cascade,
  user_id uuid not null references auth.users (id) on delete cascade,
  model_name text,
  model_number text,
  quantity integer check (quantity is null or quantity >= 0),
  notes text not null default '',
  image_path text,
  status text not null default 'pending' check (status in ('pending', 'reviewed', 'accepted', 'rejected')),
  created_at timestamptz not null default now(),
  check (model_name is null or length(model_name) <= 160),
  check (model_number is null or length(model_number) <= 100),
  check (length(notes) <= 2000)
);

create index if not exists factory_client_model_requests_created_at_idx
  on public.factory_client_model_requests (created_at desc);

alter table public.factory_clients
  add column if not exists brand_name text not null default '',
  add column if not exists code_letter text not null default '',
  add column if not exists client_number text not null default '',
  add column if not exists cash_phone text not null default '',
  add column if not exists instagram text not null default '',
  add column if not exists whatsapp text not null default '',
  add column if not exists account_period_started_at timestamptz;
update public.factory_clients
set code_letter = upper(trim(code_letter))
where length(trim(code_letter)) > 0
  and code_letter is distinct from upper(trim(code_letter));

create sequence if not exists public.factory_client_code_letter_seq;
create or replace function public.factory_code_letter(sequence_value bigint)
returns text
language plpgsql
immutable
strict
set search_path = public
as $$
declare
  value bigint := sequence_value;
  result text := '';
begin
  if value < 1 then
    raise exception 'A positive sequence value is required.';
  end if;
  while value > 0 loop
    value := value - 1;
    result := chr(65 + (value % 26)::integer) || result;
    value := value / 26;
  end loop;
  return result;
end;
$$;

do $$
declare
  client_record record;
  candidate_letter text;
begin
  for client_record in
    select id
    from public.factory_clients
    where length(trim(code_letter)) = 0
    order by created_at, id
  loop
    loop
      candidate_letter := public.factory_code_letter(
        nextval('public.factory_client_code_letter_seq')
      );
      exit when not exists (
        select 1
        from public.factory_clients
        where code_letter = candidate_letter
          and id is distinct from client_record.id
      );
    end loop;
    update public.factory_clients
    set code_letter = candidate_letter
    where id = client_record.id;
  end loop;
end;
$$;

select setval(
  'public.factory_client_code_letter_seq',
  greatest((select count(*) from public.factory_clients), 1),
  (select count(*) > 0 from public.factory_clients)
);

create or replace function public.assign_factory_client_code_letter()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if length(trim(coalesce(new.code_letter, ''))) = 0 then
    loop
      new.code_letter := public.factory_code_letter(nextval('public.factory_client_code_letter_seq'));
      exit when not exists (
        select 1 from public.factory_clients
        where code_letter = new.code_letter
          and id is distinct from new.id
      );
    end loop;
  else
    new.code_letter := upper(trim(new.code_letter));
  end if;
  if new.code_letter !~ '^[A-Z]+$' then
    raise exception 'Client code letter must contain only English letters.';
  end if;
  return new;
end;
$$;

drop trigger if exists assign_factory_client_code_letter on public.factory_clients;
create trigger assign_factory_client_code_letter
  before insert or update of code_letter on public.factory_clients
  for each row execute procedure public.assign_factory_client_code_letter();

create unique index if not exists factory_clients_code_letter_idx
  on public.factory_clients (code_letter);

create or replace function public.refresh_factory_model_codes_for_client()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.code_letter is distinct from old.code_letter then
    update public.orders
    set factory_model_code = concat(new.code_letter, '-', model_serial)
    where customer_id = new.id
      and model_serial is not null
      and factory_model_catalog_id is null;
    update public.factory_model_catalog
    set factory_model_code = concat(new.code_letter, '-', model_serial)
    where customer_id = new.id;
    update public.orders as factory_order
    set factory_model_code = catalog_model.factory_model_code
    from public.factory_model_catalog as catalog_model
    where factory_order.factory_model_catalog_id = catalog_model.id
      and factory_order.customer_id = new.id;
    update public.factory_cutting_stories as story
    set factory_model_code = catalog_model.factory_model_code
    from public.factory_model_catalog as catalog_model
    where story.catalog_model_id = catalog_model.id
      and story.customer_id = new.id;
    update public.factory_cutting_stories as story
    set factory_model_code = factory_order.factory_model_code
    from public.orders as factory_order
    where story.source_order_id = factory_order.id
      and story.customer_id = new.id;
  end if;
  return new;
end;
$$;

drop trigger if exists refresh_factory_model_codes_for_client on public.factory_clients;
create trigger refresh_factory_model_codes_for_client
  after update of code_letter on public.factory_clients
  for each row execute procedure public.refresh_factory_model_codes_for_client();

create or replace function public.sync_factory_client_profile()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.role = 'client' and new.status = 'active' then
    if not exists (
      select 1 from public.factory_clients where user_id = new.id
    ) then
      insert into public.factory_clients (user_id, name, phone)
      values (new.id, new.name, coalesce(new.phone, ''))
      on conflict (user_id) do nothing;
    end if;
  end if;
  return new;
end;
$$;

drop trigger if exists sync_factory_client_profile on public.users;
create trigger sync_factory_client_profile
  after insert or update of name, phone, role, status on public.users
  for each row execute procedure public.sync_factory_client_profile();

insert into public.factory_clients (user_id, name, phone)
select account.id, account.name, coalesce(account.phone, '')
from public.users as account
where account.role = 'client'
  and account.status = 'active'
on conflict (user_id) do nothing;

do $$
declare
  internal_client_id uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended('factory_brand_internal_client', 0));
  select id
    into internal_client_id
  from public.factory_clients
  where lower(trim(name)) = lower('براند المتميز')
  order by created_at, id
  limit 1
  for update;

  if internal_client_id is null then
    insert into public.factory_clients (name, brand_name, notes)
    values ('براند المتميز', 'براند المتميز', 'حساب العميل الداخلي لبراند المتميز')
    returning id into internal_client_id;
  else
    update public.factory_clients
    set brand_name = 'براند المتميز',
        updated_at = now()
    where id = internal_client_id;
  end if;
end;
$$;

create or replace function public.admin_link_factory_client_account(
  requested_customer_id uuid,
  requested_user_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  target_user public.users%rowtype;
  target_customer public.factory_clients%rowtype;
  current_customer_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only an active factory admin may link client accounts.';
  end if;
  if requested_user_id is null then
    raise exception 'Choose a login account to link.';
  end if;

  select *
    into target_user
  from public.users
  where id = requested_user_id
  for update;
  if not found then
    raise exception 'The requested login account does not exist.';
  end if;
  if not (
    (target_user.status = 'pending' and target_user.role is null)
    or (target_user.status = 'active' and target_user.role = 'client')
  ) then
    raise exception 'Only pending registrations or active client accounts can be linked.';
  end if;

  select id
    into current_customer_id
  from public.factory_clients
  where user_id = requested_user_id
  for update;
  if found and current_customer_id is distinct from requested_customer_id then
    raise exception 'This login is already linked to another client profile.';
  end if;

  if requested_customer_id is null then
    if target_user.status <> 'pending' or target_user.role is not null or current_customer_id is not null then
      raise exception 'A new client profile can only be created for an unlinked pending registration.';
    end if;
    update public.users
    set role = 'client',
        status = 'active',
        updated_at = now()
    where id = requested_user_id
      and status = 'pending'
      and role is null;
    if not found then
      raise exception 'The registration is no longer pending.';
    end if;
    return;
  end if;

  select *
    into target_customer
  from public.factory_clients
  where id = requested_customer_id
  for update;
  if not found then
    raise exception 'The selected client profile does not exist.';
  end if;
  if target_customer.user_id is not null and target_customer.user_id <> requested_user_id then
    raise exception 'The selected client profile is already linked to another login.';
  end if;

  update public.factory_clients
  set user_id = requested_user_id,
      updated_at = now()
  where id = requested_customer_id;

  update public.orders
  set client_id = requested_user_id
  where customer_id = requested_customer_id
    and client_id is distinct from requested_user_id;

  update public.factory_records
  set owner_id = requested_user_id
  where collection in ('payments', 'settlements')
    and owner_id is distinct from requested_user_id
    and (
      payload ->> 'customerId' = requested_customer_id::text
      or payload ->> 'customer_id' = requested_customer_id::text
      or payload ->> 'clientId' = requested_customer_id::text
      or payload ->> 'client_id' = requested_customer_id::text
    );

  update public.factory_client_model_requests
  set user_id = requested_user_id
  where client_id = requested_customer_id
    and user_id is distinct from requested_user_id;

  update public.users
  set role = 'client',
      status = 'active',
      updated_at = now()
  where id = requested_user_id
    and (
      (status = 'pending' and role is null)
      or (status = 'active' and role = 'client')
    );
  if not found then
    raise exception 'The registration changed before it could be linked.';
  end if;
end;
$$;

create or replace function public.delete_user_by_admin(target_user_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_role text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only an active factory admin may delete user profiles.';
  end if;
  if target_user_id is null or target_user_id = auth.uid() then
    raise exception 'The current account cannot be deleted through this action.';
  end if;

  select account.role
    into target_role
  from public.users as account
  where account.id = target_user_id
  for update;

  if not found then
    raise exception 'The requested user profile does not exist.';
  end if;
  if target_role = 'admin' then
    raise exception 'Admin accounts cannot be deleted through this action.';
  end if;

  delete from public.users as account
  where account.id = target_user_id;
  if not found then
    raise exception 'The requested user profile was not deleted.';
  end if;
end;
$$;

revoke all on function public.delete_user_by_admin(uuid) from public, anon, authenticated;
grant execute on function public.delete_user_by_admin(uuid) to authenticated;

create or replace function public.create_pending_factory_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  user_username text;
  user_name text;
  user_phone text;
  user_email text;
begin
  user_email := lower(trim(new.email));
  user_username := coalesce(
    nullif(new.raw_user_meta_data ->> 'username', ''),
    split_part(new.email, '@', 1)
  );
  user_name := coalesce(
    nullif(new.raw_user_meta_data ->> 'full_name', ''),
    nullif(new.raw_user_meta_data ->> 'name', ''),
    user_username
  );
  user_phone := nullif(trim(new.raw_user_meta_data ->> 'phone'), '');

  if lower(user_username) = 'zero0'
    and lower(new.email) not in (
      'zero0@accounts.al-motamayez.invalid',
      'mohamed01007033454@gmail.com'
    ) then
    raise exception 'This username is reserved.';
  end if;

  insert into public.users (
    id, name, username, email, phone, registration_name, registration_phone, role, status
  )
  values (
    new.id, user_name, user_username, user_email, user_phone, user_name, coalesce(user_phone, ''), null, 'pending'
  );
  return new;
end;
$$;

drop trigger if exists create_pending_factory_profile on auth.users;
drop trigger if exists create_pending_factory_user on auth.users;
create trigger create_pending_factory_user
  after insert on auth.users
  for each row execute procedure public.create_pending_factory_user();

create or replace function public.sync_factory_user_email()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  update public.users
  set email = lower(trim(new.email)),
      updated_at = now()
  where id = new.id
    and email is distinct from lower(trim(new.email));
  return new;
end;
$$;

drop trigger if exists sync_factory_user_email on auth.users;
create trigger sync_factory_user_email
  after update of email on auth.users
  for each row execute procedure public.sync_factory_user_email();

-- Preserve profiles created by the earlier schema without moving credentials.
do $$
begin
  if to_regclass('public.profiles') is not null then
    execute $migration$
      insert into public.users (id, name, username, role, status, created_at, updated_at)
      select id, full_name, username, role, status, created_at, updated_at
      from public.profiles
      on conflict (id) do nothing
    $migration$;
  end if;
end;
$$;

update public.users as account
set email = auth_user.email
from auth.users as auth_user
where account.id = auth_user.id
  and account.email is distinct from auth_user.email;

update public.users as account
set registration_name = coalesce(
      nullif(trim(account.registration_name), ''),
      nullif(trim(auth_user.raw_user_meta_data ->> 'full_name'), ''),
      nullif(trim(auth_user.raw_user_meta_data ->> 'name'), ''),
      account.name
    ),
    registration_phone = coalesce(
      nullif(trim(account.registration_phone), ''),
      nullif(trim(auth_user.raw_user_meta_data ->> 'phone'), ''),
      account.phone,
      ''
    )
from auth.users as auth_user
where account.id = auth_user.id;

alter table public.users enable row level security;

drop policy if exists "Users read own profile or admins read all" on public.users;
drop policy if exists "Users read own account or admins read all" on public.users;
create policy "Users read own account or admins read all"
  on public.users
  for select
  to authenticated
  using (id = auth.uid() or public.is_active_factory_admin());

drop policy if exists "Users create own pending account" on public.users;
create policy "Users create own pending account"
  on public.users
  for insert
  to authenticated
  with check (
    id = auth.uid()
    and role is null
    and status = 'pending'
    and lower(trim(coalesce(email, ''))) = lower(coalesce(auth.jwt() ->> 'email', ''))
  );

drop policy if exists "Admins activate accounts" on public.users;
create policy "Admins activate accounts"
  on public.users
  for update
  to authenticated
  using (public.is_active_factory_admin() and role is distinct from 'admin')
  with check (public.is_active_factory_admin() and role is distinct from 'admin');

drop policy if exists "Admins delete non-admin accounts" on public.users;

revoke all on public.users from anon, authenticated;
grant select, update on public.users to authenticated;
revoke delete on public.users from authenticated;
grant insert (id, name, username, email, phone, registration_name, registration_phone, role, status) on public.users to authenticated;
revoke all on function public.is_active_factory_admin() from public, anon, authenticated;
grant execute on function public.is_active_factory_admin() to authenticated;
revoke all on function public.ensure_factory_admin_profile() from public, anon, authenticated;
grant execute on function public.ensure_factory_admin_profile() to authenticated;
revoke all on function public.delete_user_by_admin(uuid) from public, anon, authenticated;
grant execute on function public.delete_user_by_admin(uuid) to authenticated;
revoke all on function public.admin_link_factory_client_account(uuid, uuid) from public, anon, authenticated;
grant execute on function public.admin_link_factory_client_account(uuid, uuid) to authenticated;
revoke all on function public.create_pending_factory_user() from public, anon, authenticated;
revoke all on function public.sync_factory_user_email() from public, anon, authenticated;

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  client_id uuid references auth.users (id) on delete set null,
  customer_id uuid references public.factory_clients (id) on delete set null,
  model_name text,
  model_number text not null default '',
  model_serial bigint,
  factory_model_code text,
  client_model_code text not null default '',
  sender_name text,
  original_total_pieces integer not null default 0 check (original_total_pieces >= 0),
  total_pieces integer not null default 0 check (total_pieces >= 0),
  status text not null default 'قيد الانتظار',
  created_at timestamptz not null default now()
);

alter table public.orders
  add column if not exists client_id uuid references auth.users (id) on delete set null,
  add column if not exists customer_id uuid references public.factory_clients (id) on delete set null;

do $$
declare
  foreign_key_name text;
begin
  for foreign_key_name in
    select constraint_row.conname
    from pg_constraint as constraint_row
    where constraint_row.conrelid = 'public.orders'::regclass
      and constraint_row.contype = 'f'
      and exists (
        select 1
        from unnest(constraint_row.conkey) as constrained_column(attnum)
        join pg_attribute as column_info
          on column_info.attrelid = constraint_row.conrelid
         and column_info.attnum = constrained_column.attnum
        where column_info.attname = 'client_id'
      )
  loop
    execute format('alter table public.orders drop constraint %I', foreign_key_name);
  end loop;
end;
$$;

alter table public.orders
  add constraint orders_client_id_fkey
    foreign key (client_id) references auth.users (id) on delete set null;

alter table public.orders
  add column if not exists model_name text,
  add column if not exists model_number text not null default '',
  add column if not exists model_serial bigint,
  add column if not exists factory_model_code text,
  add column if not exists factory_model_catalog_id uuid references public.factory_model_catalog (id) on delete set null,
  add column if not exists parent_order_id uuid references public.orders (id) on delete set null,
  add column if not exists client_model_code text not null default '',
  add column if not exists model_type text not null default 'single_tshirt'
    check (model_type in ('single_tshirt', 'single_pants', 'set')),
  add column if not exists cutting_mode text not null default 'shared'
    check (cutting_mode in ('shared', 'separate')),
  add column if not exists set_pricing_mode text not null default 'set'
    check (set_pricing_mode in ('set', 'components')),
  add column if not exists tshirt_price numeric(12, 2) not null default 0,
  add column if not exists pants_price numeric(12, 2) not null default 0,
  add column if not exists component_quantities jsonb not null default '{"tshirt":0,"pants":0}'::jsonb,
  add column if not exists delivered_components jsonb not null default '{"tshirt":0,"pants":0}'::jsonb,
  add column if not exists component_cutting_data jsonb not null default '{}'::jsonb
    check (jsonb_typeof(component_cutting_data) = 'object'),
  add column if not exists sewing_component_quantities jsonb not null default '{"tshirt":0,"pants":0}'::jsonb
    check (jsonb_typeof(sewing_component_quantities) = 'object'),
  add column if not exists sewing_component_in_progress text
    check (sewing_component_in_progress is null or sewing_component_in_progress in ('tshirt', 'pants')),
  add column if not exists partial_delivery_enabled boolean not null default false,
  add column if not exists workflow_archived_at timestamptz,
  add column if not exists sender_name text,
  add column if not exists original_total_pieces integer,
  add column if not exists colors text not null default '',
  add column if not exists color_names jsonb not null default '{}'::jsonb,
  add column if not exists sizes text not null default '',
  add column if not exists total_pieces integer not null default 0,
  add column if not exists delivered_pieces integer not null default 0,
  add column if not exists price_per_piece numeric(12, 2) not null default 0,
  add column if not exists paid_amount numeric(12, 2) not null default 0,
  add column if not exists operational_expenses numeric(14, 2) not null default 0,
  add column if not exists expected_delivery_date date,
  add column if not exists model_image_url text,
  add column if not exists model_image_url_2 text,
  add column if not exists priority text not null default 'عادي',
  add column if not exists production_type text not null default 'full_cutting',
  add column if not exists work_stages text[] not null default array['cutting', 'sewing', 'finishing']::text[],
  add column if not exists pricing_mode text not null default 'total',
  add column if not exists stage_prices jsonb not null default '{}'::jsonb,
  add column if not exists color_size_distribution jsonb not null default '{"colors":[]}'::jsonb,
  add column if not exists archived_at timestamptz;

update public.orders
set client_model_code = trim(model_number)
where length(trim(coalesce(client_model_code, ''))) = 0
  and length(trim(coalesce(model_number, ''))) > 0;

drop table if exists pg_temp.factory_model_code_migration;
create temporary table factory_model_code_migration as
with model_sources as (
  select 'catalog'::text as source_kind, id as source_id, customer_id, created_at
  from public.factory_model_catalog
  union all
  select 'order'::text as source_kind, id as source_id, customer_id, created_at
  from public.orders
  where factory_model_catalog_id is null
    and parent_order_id is null
),
numbered_sources as (
  select source_kind,
         source_id,
         row_number() over (
           order by created_at, source_kind, source_id
         ) as model_serial
  from model_sources
)
select source_kind, source_id, model_serial
from numbered_sources;

update public.factory_model_catalog as catalog_model
set model_serial = migration.model_serial
from factory_model_code_migration as migration
where migration.source_kind = 'catalog'
  and catalog_model.id = migration.source_id;

update public.orders as factory_order
set model_serial = migration.model_serial
from factory_model_code_migration as migration
where migration.source_kind = 'order'
  and factory_order.id = migration.source_id;

update public.orders as child_order
set model_serial = parent_order.model_serial
from public.orders as parent_order
where child_order.parent_order_id = parent_order.id
  and child_order.factory_model_catalog_id is null;

alter table public.factory_model_catalog
  alter column model_serial set not null;
drop index if exists public.factory_model_catalog_customer_serial_idx;
create unique index if not exists factory_model_catalog_model_serial_idx
  on public.factory_model_catalog (model_serial);

update public.orders as factory_order
set factory_model_code = concat(client.code_letter, '-', factory_order.model_serial)
from public.factory_clients as client
where client.id = factory_order.customer_id
  and factory_order.model_serial is not null
  and factory_order.factory_model_catalog_id is null;

update public.factory_model_catalog
set factory_model_code = 'MIG-' || id::text;

update public.factory_model_catalog as catalog_model
set factory_model_code = concat(client.code_letter, '-', catalog_model.model_serial)
from public.factory_clients as client
where client.id = catalog_model.customer_id;

update public.orders as factory_order
set factory_model_code = catalog_model.factory_model_code
from public.factory_model_catalog as catalog_model
where factory_order.factory_model_catalog_id = catalog_model.id;

drop table pg_temp.factory_model_code_migration;

create unique index if not exists orders_root_model_serial_idx
  on public.orders (model_serial)
  where model_serial is not null
    and factory_model_catalog_id is null
    and parent_order_id is null;

do $$
declare
  highest_serial bigint;
  previous_customer_counter bigint := 0;
begin
  if to_regclass('public.factory_model_code_counters') is not null then
    execute 'select coalesce(max(last_serial), 0) from public.factory_model_code_counters'
      into previous_customer_counter;
  end if;

  select greatest(
    coalesce((select max(model_serial) from public.orders
              where factory_model_catalog_id is null and parent_order_id is null), 0),
    coalesce((select max(model_serial) from public.factory_model_catalog), 0),
    previous_customer_counter
  )
  into highest_serial;

  perform setval(
    'public.factory_model_serial_seq',
    greatest(highest_serial, 1),
    highest_serial > 0
  );
end;
$$;

drop index if exists public.orders_model_serial_idx;
drop index if exists public.orders_factory_model_code_idx;
create index if not exists orders_model_serial_idx
  on public.orders (model_serial) where model_serial is not null;
create index if not exists orders_factory_model_code_idx
  on public.orders (factory_model_code) where factory_model_code is not null;

create or replace function public.assign_factory_model_serial()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  customer_letter text;
  parent_model public.orders%rowtype;
  catalog_model public.factory_model_catalog%rowtype;
begin
  if tg_op = 'INSERT' then
    if new.factory_model_catalog_id is not null then
      select * into catalog_model
      from public.factory_model_catalog
      where id = new.factory_model_catalog_id
      for key share;
      if not found or catalog_model.customer_id is distinct from new.customer_id then
        raise exception 'The registered catalog model does not match the selected client.';
      end if;
      new.model_serial := null;
      new.factory_model_code := catalog_model.factory_model_code;
    elsif new.parent_order_id is not null then
      select * into parent_model
      from public.orders
      where id = new.parent_order_id
      for key share;
      if not found
         or (parent_model.model_serial is null and parent_model.factory_model_catalog_id is null)
         or parent_model.factory_model_code is null then
        raise exception 'The source model for this cutting replication no longer exists.';
      end if;
      new.model_serial := parent_model.model_serial;
      new.factory_model_catalog_id := parent_model.factory_model_catalog_id;
      new.factory_model_code := parent_model.factory_model_code;
      new.parent_order_id := coalesce(parent_model.parent_order_id, parent_model.id);
    else
      if new.customer_id is not null then
        select code_letter into customer_letter
        from public.factory_clients
        where id = new.customer_id;
        if not found then
          raise exception 'The selected factory customer does not exist.';
        end if;
        new.model_serial := public.next_factory_model_serial(new.customer_id);
        new.factory_model_code := concat(customer_letter, '-', new.model_serial);
      else
        perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));
        new.model_serial := nextval('public.factory_model_serial_seq');
      end if;
    end if;
  end if;
  new.client_model_code := coalesce(trim(new.client_model_code), '');
  return new;
end;
$$;

drop trigger if exists assign_factory_model_serial on public.orders;
create trigger assign_factory_model_serial
  before insert or update of customer_id, model_serial, client_model_code, factory_model_catalog_id on public.orders
  for each row execute procedure public.assign_factory_model_serial();

alter table public.orders
  drop column if exists remaining_amount,
  drop column if exists total_amount,
  drop column if exists expected_total_amount;

alter table public.orders
  drop constraint if exists orders_production_type_check,
  add constraint orders_production_type_check
    check (production_type in ('full_cutting', 'ready_sewing')),
  drop constraint if exists orders_work_stages_check,
  add constraint orders_work_stages_check
    check (
      cardinality(work_stages) > 0
      and array_position(work_stages, '') is null
    ),
  drop constraint if exists orders_pricing_mode_check,
  add constraint orders_pricing_mode_check
    check (pricing_mode in ('total', 'stages')),
  drop constraint if exists orders_stage_prices_check,
  add constraint orders_stage_prices_check
    check (jsonb_typeof(stage_prices) = 'object'),
  drop constraint if exists orders_operational_expenses_check,
  add constraint orders_operational_expenses_check
    check (operational_expenses >= 0);

alter table public.orders
  add column total_amount numeric(14, 2)
    generated always as (
      delivered_pieces * price_per_piece
      + case when delivered_pieces > 0 then operational_expenses else 0 end
    ) stored,
  add column expected_total_amount numeric(14, 2)
    generated always as (
      case
        when status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق') then 0
        else greatest(total_pieces - delivered_pieces, 0) * price_per_piece
          + case when delivered_pieces = 0 then operational_expenses else 0 end
      end
    ) stored,
  add column remaining_amount numeric(14, 2)
    generated always as (
      delivered_pieces * price_per_piece
      + case when delivered_pieces > 0 then operational_expenses else 0 end
      - paid_amount
    ) stored;

create table if not exists public.production_stages (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id) on delete cascade,
  stage_name text not null check (stage_name in ('cutting', 'sewing', 'finishing', 'ironing', 'printing', 'packaging', 'sorting', 'delivery')),
  worker_id uuid references auth.users (id) on delete set null,
  worker_name text,
  fabric text,
  fabric_details text not null default '',
  external_fabric_source text not null default '',
  external_fabric_unit text not null default '',
  bolt_count integer not null default 0 check (bolt_count >= 0),
  layer_count integer not null default 0 check (layer_count >= 0),
  color_ply_data jsonb not null default '{}'::jsonb,
  technical_notes text not null default '',
  line_name text,
  target_quantity integer not null default 0 check (target_quantity >= 0),
  completed_quantity integer not null default 0 check (completed_quantity >= 0 and completed_quantity <= target_quantity),
  status text not null default 'معلق',
  updated_at timestamptz not null default now(),
  unique (order_id, stage_name)
);

alter table public.production_stages
  add column if not exists worker_id uuid references auth.users (id) on delete set null,
  add column if not exists cutter_name text not null default '',
  add column if not exists fabric text,
  add column if not exists fabric_details text not null default '',
  add column if not exists external_fabric_source text not null default '',
  add column if not exists external_fabric_unit text not null default '',
  add column if not exists fabric_id uuid,
  add column if not exists fabric_quantity numeric(14, 3) not null default 0 check (fabric_quantity >= 0),
  add column if not exists fabric_lines jsonb not null default '[]'::jsonb,
  add column if not exists bolt_count integer not null default 0,
  add column if not exists layer_count integer not null default 0,
  add column if not exists color_ply_data jsonb not null default '{}'::jsonb,
  add column if not exists technical_notes text not null default '',
  add column if not exists line_name text,
  add column if not exists target_quantity integer not null default 0,
  add column if not exists completed_quantity integer not null default 0;

alter table public.production_stages
  drop constraint if exists production_stages_fabric_lines_check,
  add constraint production_stages_fabric_lines_check
    check (jsonb_typeof(fabric_lines) = 'array');

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

drop function if exists public.read_factory_cutting_drafts();
drop function if exists public.save_factory_cutting_draft(uuid, jsonb);
drop function if exists public.delete_factory_cutting_draft(uuid);
do $$
begin
  if to_regclass('public.factory_cutting_drafts') is not null then
    execute 'revoke all on table public.factory_cutting_drafts from public, anon, authenticated';
    execute 'alter table public.factory_cutting_drafts enable row level security';
  end if;
end;
$$;

create table if not exists private.orphaned_production_stages (
  stage_id uuid primary key,
  order_id uuid not null,
  archived_at timestamptz not null default now(),
  stage_data jsonb not null
);

revoke all on table private.orphaned_production_stages from public, anon, authenticated;

insert into private.orphaned_production_stages (stage_id, order_id, stage_data)
select stage.id, stage.order_id, to_jsonb(stage)
from public.production_stages as stage
where not exists (
  select 1
  from public.orders as factory_order
  where factory_order.id = stage.order_id
)
on conflict (stage_id) do nothing;

delete from public.production_stages as stage
where not exists (
  select 1
  from public.orders as factory_order
  where factory_order.id = stage.order_id
);

alter table public.production_stages
  drop constraint if exists production_stages_order_id_fkey,
  add constraint production_stages_order_id_fkey
    foreign key (order_id) references public.orders (id) on delete cascade;

update public.production_stages
set stage_name = case lower(trim(stage_name))
  when 'تقطيع' then 'cutting'
  when 'قص' then 'cutting'
  when 'خياطة' then 'sewing'
  when 'تشطيب' then 'finishing'
  when 'طباعة' then 'printing'
  when 'فرز' then 'sorting'
  when 'تسليم' then 'delivery'
  else stage_name
end
where lower(trim(stage_name)) in ('تقطيع', 'قص', 'خياطة', 'تشطيب', 'طباعة', 'فرز', 'تسليم');

alter table public.production_stages
  drop constraint if exists production_stages_stage_name_check,
  add constraint production_stages_stage_name_check
    check (
      stage_name = 'delivery'
      or (
        length(btrim(stage_name)) between 1 and 50
        and stage_name !~ '[[:cntrl:]]'
      )
    );

update public.production_stages as stage
set target_quantity = greatest(factory_order.total_pieces, stage.completed_quantity)
from public.orders as factory_order
where stage.order_id = factory_order.id
  and stage.target_quantity = 0;

update public.production_stages
set target_quantity = completed_quantity
where target_quantity < completed_quantity;

alter table public.orders
  drop constraint if exists orders_total_pieces_positive,
  drop constraint if exists orders_total_pieces_check,
  drop constraint if exists orders_original_total_pieces_check,
  drop constraint if exists orders_delivered_pieces_range,
  drop constraint if exists orders_delivered_pieces_nonnegative,
  drop constraint if exists orders_amounts_range,
  drop constraint if exists orders_paid_amount_nonnegative,
  drop constraint if exists orders_factory_status_check;

update public.orders as factory_order
set model_name = coalesce(
      nullif(trim(factory_order.model_name), ''),
      nullif(trim(factory_order.model_number), ''),
      'موديل'
    ),
    model_number = coalesce(nullif(trim(factory_order.model_number), ''), ''),
    total_pieces = greatest(coalesce(factory_order.total_pieces, 0), 0),
    original_total_pieces = coalesce(
      factory_order.original_total_pieces,
      greatest(coalesce(factory_order.total_pieces, 0), 0)
    ),
    price_per_piece = greatest(coalesce(factory_order.price_per_piece, 0), 0),
    paid_amount = greatest(coalesce(factory_order.paid_amount, 0), 0),
    delivered_pieces = greatest(
      coalesce(factory_order.delivered_pieces, 0),
      greatest(coalesce((
        select stage.completed_quantity
        from public.production_stages as stage
        where stage.order_id = factory_order.id
          and stage.stage_name = 'delivery'
        limit 1
      ), 0), 0)
    ),
    status = case trim(factory_order.status)
      when 'تم التسليم' then 'تم التسليم'
      when 'تم التسليم والإغلاق' then 'تم التسليم'
      when 'تم التسليم بالكامل' then 'تم التسليم'
      when 'مكتمل' then case
        when coalesce(factory_order.delivered_pieces, 0) >= greatest(coalesce(factory_order.total_pieces, 0), 0)
          and coalesce(factory_order.total_pieces, 0) > 0
          then 'تم التسليم'
        else 'تمت الخياطة'
      end
      when 'تم الانتهاء' then 'تم التسليم'
      when 'جاهز للتسليم' then 'جاهز للتسليم'
      when 'قيد الانتظار' then 'قيد الانتظار'
      when 'معلق' then 'قيد الانتظار'
      when 'تحت الإنشاء' then 'قيد الانتظار'
      when 'قيد الفرش' then 'قيد الفرش'
      when 'تم الفرش' then 'تم الفرش'
      when 'جاهز للقص' then 'جاهز للقص'
      when 'تم الفرش / جاهز للقص' then 'جاهز للقص'
      when 'تم القص' then 'تم القص'
      when 'في انتظار الخياطة' then 'في انتظار الخياطة'
      when 'معلق - في انتظار الخياطة' then 'في انتظار الخياطة'
      when 'في الخياطة' then 'جاري الخياطة'
      when 'جاري الخياطة' then 'جاري الخياطة'
      when 'تمت الخياطة' then 'تمت الخياطة'
      when 'جاري التشطيب' then 'جاري التشطيب'
      when 'تم التشطيب' then 'تم التشطيب'
      when 'جاري المكواة' then 'جاري المكواة'
      when 'تم الكي' then 'تم الكي'
      when 'جاري الطباعة' then 'جاري الطباعة'
      when 'تمت الطباعة' then 'تمت الطباعة'
      when 'جاري التكييس' then 'جاري التكييس'
      when 'تم التكييس' then 'تم التكييس'
      when 'جاري الفرز' then 'جاري الفرز'
      when 'تم الفرز' then 'تم الفرز'
      when 'متاح للإمبلاج / التعبئة' then 'تمت الخياطة'
      when 'في الخط' then 'جاري الخياطة'
      when 'تحت التصنيع' then 'قيد الفرش'
      when 'قيد الإنتاج' then 'قيد الفرش'
      else 'قيد الانتظار'
    end;

alter table public.orders
  alter column total_pieces set default 0,
  alter column total_pieces set not null,
  alter column original_total_pieces set default 0,
  alter column original_total_pieces set not null,
  alter column delivered_pieces set default 0,
  alter column delivered_pieces set not null,
  alter column price_per_piece set default 0,
  alter column price_per_piece set not null,
  alter column paid_amount set default 0,
  alter column paid_amount set not null,
  alter column model_name drop not null;

alter table public.orders
  alter column status set default 'قيد الانتظار';
alter table public.orders
  add constraint orders_total_pieces_check check (total_pieces >= 0),
  add constraint orders_original_total_pieces_check check (original_total_pieces >= 0),
  add constraint orders_delivered_pieces_nonnegative check (delivered_pieces >= 0),
  add constraint orders_paid_amount_nonnegative check (paid_amount >= 0),
  add constraint orders_factory_status_check check (
    status in (
      'قيد الانتظار', 'قيد الفرش', 'تم الفرش', 'جاهز للقص', 'تم القص',
      'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة', 'جاري التشطيب', 'تم التشطيب',
      'جاري المكواة', 'تم الكي', 'جاري الطباعة', 'تمت الطباعة',
      'جاري التكييس', 'تم التكييس', 'جاري الفرز', 'تم الفرز', 'مكتمل', 'جاهز للتسليم', 'تم التسليم'
    )
    or (
      length(status) between 4 and 55
      and (status like 'جاري %' or status like 'تم %')
    )
  );

update public.orders as factory_order
set status = 'في انتظار الخياطة'
where factory_order.status = 'جاري الخياطة'
  and exists (
    select 1
    from public.production_stages as sewing_stage
    where sewing_stage.order_id = factory_order.id
      and sewing_stage.stage_name = 'sewing'
      and sewing_stage.status = 'متاح للخياطة'
  );

do $$
begin
  if not exists (
    select 1
    from pg_constraint
    where conrelid = 'public.production_stages'::regclass
      and conname = 'production_stages_completed_not_over_target'
  ) then
    alter table public.production_stages
      add constraint production_stages_completed_not_over_target
      check (completed_quantity <= target_quantity);
  end if;
end;
$$;

update public.orders as factory_order
set customer_id = customer.id
from public.factory_clients as customer
where factory_order.customer_id is null
  and customer.user_id = factory_order.client_id;

create or replace function public.create_factory_order_stages()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  insert into public.production_stages (order_id, stage_name, target_quantity)
  select new.id, selected_stage.stage_name, new.total_pieces
  from unnest(new.work_stages || array['delivery']::text[]) as selected_stage(stage_name);
  return new;
end;
$$;

drop trigger if exists create_factory_order_stages on public.orders;
create trigger create_factory_order_stages
  after insert on public.orders
  for each row execute procedure public.create_factory_order_stages();

insert into public.production_stages (order_id, stage_name, target_quantity)
select factory_order.id, stage.stage_name, factory_order.total_pieces
from public.orders as factory_order
cross join lateral unnest(factory_order.work_stages || array['delivery']::text[]) as stage(stage_name)
where not exists (
  select 1
  from public.production_stages as existing_stage
  where existing_stage.order_id = factory_order.id
    and existing_stage.stage_name = stage.stage_name
);

drop function if exists public.save_factory_order(uuid, text, text, integer, text);
drop function if exists public.save_factory_order(uuid, text, text, integer, text, text, text);
drop function if exists public.save_factory_order(uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric);

create or replace function public.read_factory_orders_admin()
returns setof public.orders
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can read financial order details.';
  end if;

  return query
    select factory_order.*
    from public.orders as factory_order
    order by factory_order.created_at desc;
end;
$$;

drop function if exists public.read_factory_orders_client();
create function public.read_factory_orders_client()
returns table (
  id uuid,
  client_id uuid,
  customer_id uuid,
  model_name text,
  model_number text,
  model_serial bigint,
  factory_model_code text,
  client_model_code text,
  model_type text,
  cutting_mode text,
  set_pricing_mode text,
  tshirt_price numeric,
  pants_price numeric,
  component_quantities jsonb,
  delivered_components jsonb,
  production_type text,
  work_stages text[],
  sender_name text,
  colors text,
  color_size_distribution jsonb,
  color_names jsonb,
  sizes text,
  original_total_pieces integer,
  total_pieces integer,
  delivered_pieces integer,
  archived_at timestamptz,
  expected_delivery_date date,
  model_image_url text,
  model_image_url_2 text,
  price_per_piece numeric,
  operational_expenses numeric,
  total_amount numeric,
  expected_total_amount numeric,
  paid_amount numeric,
  remaining_amount numeric,
  status text,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_active_factory_role(array['client']) then
    raise exception 'Only active clients can read their order totals.';
  end if;

  return query
    select factory_order.id,
           factory_order.client_id,
           factory_order.customer_id,
           factory_order.model_name,
           factory_order.model_number,
           factory_order.model_serial,
           factory_order.factory_model_code,
           factory_order.client_model_code,
           factory_order.model_type,
           factory_order.cutting_mode,
           factory_order.set_pricing_mode,
           factory_order.tshirt_price,
           factory_order.pants_price,
           factory_order.component_quantities,
           factory_order.delivered_components,
           factory_order.production_type,
           factory_order.work_stages,
           factory_order.sender_name,
           factory_order.colors,
           factory_order.color_size_distribution,
           factory_order.color_names,
           factory_order.sizes,
           factory_order.original_total_pieces,
           factory_order.total_pieces,
           factory_order.delivered_pieces,
           factory_order.archived_at,
           factory_order.expected_delivery_date,
           factory_order.model_image_url,
           factory_order.model_image_url_2,
           factory_order.price_per_piece,
           factory_order.operational_expenses,
           factory_order.total_amount,
           factory_order.expected_total_amount,
           factory_order.paid_amount,
           factory_order.remaining_amount,
           factory_order.status,
           factory_order.created_at
    from public.orders as factory_order
    where factory_order.client_id = auth.uid()
       or public.owns_factory_client_profile(factory_order.customer_id)
    order by factory_order.created_at desc;
end;
$$;

drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric, date);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric, date, text);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb, text[], text, jsonb);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb, text[], text, jsonb, numeric);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb, text[], text, jsonb, numeric);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb, text[], text, jsonb, numeric, text);
drop function if exists public.save_factory_order(uuid, uuid, text, text, integer, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb, text[], text, jsonb, numeric, text, text);
create function public.save_factory_order(
  requested_order_id uuid,
  requested_customer_id uuid,
  requested_model_name text,
  requested_model_number text,
  requested_quantity integer,
  requested_original_quantity integer,
  requested_status text,
  requested_fabric text,
  requested_line_name text,
  requested_colors text,
  requested_sizes text,
  requested_delivered_pieces integer,
  requested_price_per_piece numeric,
  requested_paid_amount numeric,
  requested_expected_delivery_date date,
  requested_model_image_url text,
  requested_priority text,
  requested_color_names jsonb,
  requested_production_type text,
  requested_color_size_distribution jsonb,
  requested_work_stages text[],
  requested_pricing_mode text,
  requested_stage_prices jsonb,
  requested_operational_expenses numeric,
  requested_client_model_code text,
  requested_model_image_url_2 text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_order_id uuid;
  matched_customer_id uuid;
  current_customer_id uuid;
  current_price_per_piece numeric;
  current_status text;
  current_total_pieces integer;
  current_original_total_pieces integer;
  current_workflow_archived_at timestamptz;
  current_work_stages text[];
  current_stage_prices jsonb;
  matched_client_id uuid;
  resolved_model_name text;
  normalized_color_names jsonb;
  requested_initial_stage text;
  requested_initial_stage_status text;
  recorded_stage record;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can create or edit factory orders.';
  end if;

  if requested_order_id is not null then
    select work_stages, stage_prices
      into current_work_stages, current_stage_prices
    from public.orders
    where id = requested_order_id
    for update;
    if found then
      for recorded_stage in
        select stage.stage_name
        from public.production_stages as stage
        where stage.order_id = requested_order_id
          and stage.stage_name <> 'delivery'
          and not (stage.stage_name = any(coalesce(requested_work_stages, '{}'::text[])))
          and (
            stage.completed_quantity > 0
            or stage.status not in ('معلق', 'قيد الانتظار')
            or stage.worker_id is not null
            or nullif(trim(coalesce(stage.worker_name, '')), '') is not null
            or nullif(trim(coalesce(stage.cutter_name, '')), '') is not null
            or nullif(trim(coalesce(stage.fabric, '')), '') is not null
            or stage.fabric_id is not null
            or stage.layer_count > 0
            or stage.bolt_count > 0
            or stage.fabric_quantity > 0
            or nullif(trim(coalesce(stage.technical_notes, '')), '') is not null
          )
        order by coalesce(array_position(current_work_stages, stage.stage_name), 2147483647),
          stage.stage_name
      loop
        requested_work_stages := array_append(
          coalesce(requested_work_stages, '{}'::text[]),
          recorded_stage.stage_name
        );
        if requested_pricing_mode = 'stages'
           and coalesce(jsonb_typeof(requested_stage_prices), '') = 'object' then
          requested_stage_prices := jsonb_set(
            requested_stage_prices,
            array[recorded_stage.stage_name],
            coalesce(current_stage_prices -> recorded_stage.stage_name, to_jsonb('0'::text)),
            true
          );
        end if;
      end loop;
      if requested_pricing_mode = 'stages'
         and coalesce(jsonb_typeof(requested_stage_prices), '') = 'object' then
        select coalesce(sum(
          case
            when stage_price.price ~ '^[0-9]+([.][0-9]{1,2})?$'
              then stage_price.price::numeric
            else 0
          end
        ), 0)
          into requested_price_per_piece
        from jsonb_each_text(requested_stage_prices) as stage_price(stage_name, price);
      end if;
    end if;
  end if;

  if (length(trim(coalesce(requested_model_name, ''))) = 0
      and length(trim(coalesce(requested_model_number, ''))) = 0)
    or requested_customer_id is null
    or requested_quantity is null
    or requested_quantity < 0
    or requested_original_quantity is null
    or requested_original_quantity < 0
    or requested_delivered_pieces is null
    or requested_delivered_pieces < 0
    or (requested_quantity = 0 and requested_delivered_pieces > 0)
    or (
      requested_order_id is null
      and (
        (requested_delivered_pieces > 0 and requested_status is distinct from 'تم التسليم')
        or (requested_status = 'تم التسليم' and requested_delivered_pieces = 0)
      )
    )
    or requested_price_per_piece is null
    or requested_price_per_piece < 0
    or requested_price_per_piece > 9999999999.99
    or requested_paid_amount is null
    or requested_paid_amount < 0
    or requested_operational_expenses is null
    or requested_operational_expenses < 0
    or requested_operational_expenses > 999999999999.99
    or length(coalesce(requested_client_model_code, '')) > 120
    or requested_production_type is null
    or requested_production_type not in ('full_cutting', 'ready_sewing')
    or coalesce(cardinality(requested_work_stages), 0) = 0
    or cardinality(requested_work_stages) <> (
      select count(distinct lower(btrim(selected.selected_stage)))
      from unnest(requested_work_stages) as selected(selected_stage)
    )
    or exists (
      select 1
      from unnest(requested_work_stages) as selected(selected_stage)
      where length(btrim(selected_stage)) not between 1 and 50
         or selected_stage <> btrim(selected_stage)
         or lower(btrim(selected_stage)) = any(array[
           'delivery',
           'قص', 'خياطة', 'تشطيب', 'مكوى', 'طباعة', 'تكييس / أمبلاج', 'فرز',
           'التشطيب', 'المكواة', 'الكي', 'الطباعة', 'التكييس', 'الفرز'
         ]::text[])
         or selected_stage ~ '[[:cntrl:]]'
    )
    or requested_pricing_mode is null
    or requested_pricing_mode not in ('total', 'stages')
    or coalesce(jsonb_typeof(requested_stage_prices), '') <> 'object'
    or (requested_pricing_mode = 'total' and requested_stage_prices <> '{}'::jsonb)
    or (
      requested_pricing_mode = 'stages'
      and (
        exists (
          select 1
          from jsonb_each_text(
            case when jsonb_typeof(requested_stage_prices) = 'object'
              then requested_stage_prices else '{}'::jsonb end
          ) as stage_price(stage_name, price)
          where not (stage_name = any(requested_work_stages))
             or price !~ '^[0-9]+([.][0-9]{1,2})?$'
        )
        or (
          select count(*)
          from jsonb_object_keys(
            case when jsonb_typeof(requested_stage_prices) = 'object'
              then requested_stage_prices else '{}'::jsonb end
          ) as stage_price_key(key)
        ) <> cardinality(requested_work_stages)
        or exists (
          select 1
          from unnest(requested_work_stages) as selected(selected_stage)
          where not (requested_stage_prices ? selected.selected_stage)
        )
        or (
          select coalesce(sum(
            case
              when stage_price.price ~ '^[0-9]+([.][0-9]{1,2})?$'
                then stage_price.price::numeric
              else 0
            end
          ), 0)
          from jsonb_each_text(
            case when jsonb_typeof(requested_stage_prices) = 'object'
              then requested_stage_prices else '{}'::jsonb end
          ) as stage_price(stage_name, price)
        ) <> requested_price_per_piece
      )
    )
    or coalesce(jsonb_typeof(requested_color_names), '') <> 'object'
    or coalesce(jsonb_typeof(requested_color_size_distribution), '') <> 'object'
    or coalesce(jsonb_typeof(requested_color_size_distribution -> 'colors'), '') <> 'array'
    or exists (
      select 1
      from jsonb_array_elements(
        case
          when jsonb_typeof(requested_color_size_distribution) = 'object'
           and jsonb_typeof(requested_color_size_distribution -> 'colors') = 'array'
            then requested_color_size_distribution -> 'colors'
          else '[]'::jsonb
        end
      ) as color_entry(value)
      where jsonb_typeof(color_entry.value) <> 'object'
         or coalesce(color_entry.value ->> 'color', '') !~ '^#[0-9A-Fa-f]{6}$'
         or length(trim(coalesce(color_entry.value ->> 'name', ''))) not between 1 and 64
         or coalesce(jsonb_typeof(color_entry.value -> 'sizes'), '') <> 'object'
         or exists (
           select 1
           from jsonb_each(
             case
               when jsonb_typeof(color_entry.value -> 'sizes') = 'object'
                 then color_entry.value -> 'sizes'
               else '{}'::jsonb
             end
           ) as size_entry(size_name, size_count)
           where coalesce(size_entry.size_count #>> '{}', '') !~ '^[0-9]+$'
         )
    )
    or (
      jsonb_array_length(
        case
          when jsonb_typeof(requested_color_size_distribution) = 'object'
           and jsonb_typeof(requested_color_size_distribution -> 'colors') = 'array'
            then requested_color_size_distribution -> 'colors'
          else '[]'::jsonb
        end
      ) > 0
      and (
        select coalesce(sum(
          case
            when size_entry.size_count #>> '{}' ~ '^[0-9]+$'
              then (size_entry.size_count #>> '{}')::numeric
            else 0
          end
        ), 0)
        from jsonb_array_elements(
          case
            when jsonb_typeof(requested_color_size_distribution) = 'object'
             and jsonb_typeof(requested_color_size_distribution -> 'colors') = 'array'
              then requested_color_size_distribution -> 'colors'
            else '[]'::jsonb
          end
        ) as color_entry(value)
        cross join lateral jsonb_each(
          case
            when jsonb_typeof(color_entry.value -> 'sizes') = 'object'
              then color_entry.value -> 'sizes'
            else '{}'::jsonb
          end
        ) as size_entry(size_name, size_count)
      ) <> requested_quantity
    )
    or exists (
      select 1
      from jsonb_each_text(
        case
          when jsonb_typeof(requested_color_names) = 'object' then requested_color_names
          else '{}'::jsonb
        end
      ) as color_entry(color_hex, color_name)
      where color_hex !~ '^#[0-9A-Fa-f]{6}$'
         or length(trim(color_name)) = 0
         or length(trim(color_name)) > 64
    )
    or exists (
      select 1
      from unnest(string_to_array(coalesce(requested_colors, ''), ',')) as selected_color(color_hex)
      where trim(selected_color.color_hex) ~ '^#[0-9A-Fa-f]{6}$'
        and not exists (
          select 1
          from jsonb_each_text(
            case
              when jsonb_typeof(requested_color_names) = 'object' then requested_color_names
              else '{}'::jsonb
            end
          ) as named_color(color_hex, color_name)
          where upper(named_color.color_hex) = upper(trim(selected_color.color_hex))
        )
    )
    or requested_priority is null
    or requested_priority not in ('عادي', 'مرتفع', 'عاجل')
    or requested_status is null
    or requested_status not in (
      'قيد الانتظار', 'قيد الفرش', 'تم الفرش', 'جاهز للقص',
      'تم القص', 'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة', 'جاري التشطيب', 'تم التشطيب',
      'جاري المكواة', 'تم الكي', 'جاري الطباعة', 'تمت الطباعة',
      'جاري التكييس', 'تم التكييس', 'جاري الفرز', 'تم الفرز', 'مكتمل', 'جاهز للتسليم', 'تم التسليم'
    ) then
    raise exception 'Invalid factory order data.';
  end if;

  select coalesce(jsonb_object_agg(upper(color_hex), trim(color_name)), '{}'::jsonb)
    into normalized_color_names
  from jsonb_each_text(requested_color_names) as color_entry(color_hex, color_name);

  select customer.id, customer.user_id
    into matched_customer_id, matched_client_id
  from public.factory_clients as customer
  where customer.id = requested_customer_id
  for update;

  if matched_customer_id is null then
    raise exception 'The selected factory customer does not exist.';
  end if;

  resolved_model_name := coalesce(
    nullif(trim(coalesce(requested_model_name, '')), ''),
    nullif(trim(coalesce(requested_model_number, '')), '')
  );

  if requested_order_id is null then
    requested_initial_stage := case requested_status
      when 'تم القص' then 'sewing'
      when 'في انتظار الخياطة' then 'sewing'
      when 'جاري الخياطة' then 'sewing'
      when 'تمت الخياطة' then 'sewing'
      when 'جاري التشطيب' then 'finishing'
      when 'تم التشطيب' then 'finishing'
      when 'جاري المكواة' then 'ironing'
      when 'تم الكي' then 'ironing'
      when 'جاري الطباعة' then 'printing'
      when 'تمت الطباعة' then 'printing'
      when 'جاري التكييس' then 'packaging'
      when 'تم التكييس' then 'packaging'
      when 'جاري الفرز' then 'sorting'
      when 'تم الفرز' then 'sorting'
      else null
    end;
    if requested_initial_stage is null then
      select selected_stage.stage_name
        into requested_initial_stage
      from unnest(requested_work_stages) with ordinality as selected_stage(stage_name, position)
      where selected_stage.stage_name not in ('cutting', 'sewing')
        and requested_status in (
          'جاري ' || selected_stage.stage_name,
          'تم ' || selected_stage.stage_name
        )
      order by selected_stage.position
      limit 1;
    end if;
    if requested_initial_stage is not null
       and requested_production_type <> 'ready_sewing' then
      raise exception 'Choose the pre-cut production path before entering an advanced production status.';
    end if;
    if requested_production_type = 'ready_sewing' then
      if 'cutting' = any(requested_work_stages) then
        raise exception 'Pre-cut models cannot include a cutting stage.';
      end if;
      if requested_initial_stage is null
         or not (requested_initial_stage = any(requested_work_stages)) then
        raise exception 'Choose an active status that matches one of the selected production stages.';
      end if;
      requested_initial_stage_status := case
        when requested_status in ('تم القص', 'في انتظار الخياطة') then 'متاح للخياطة'
        when requested_status in (
          'تمت الخياطة', 'تم التشطيب', 'تم الكي', 'تمت الطباعة', 'تم التكييس', 'تم الفرز'
        ) or requested_status = case requested_initial_stage
          when 'finishing' then 'تم التشطيب'
          when 'ironing' then 'تم الكي'
          when 'printing' then 'تمت الطباعة'
          when 'packaging' then 'تم التكييس'
          when 'sorting' then 'تم الفرز'
          else 'تم ' || requested_initial_stage
        end then 'مكتمل'
        else case requested_initial_stage
          when 'sewing' then 'قيد الخياطة'
          else 'قيد التنفيذ'
        end
      end;
    end if;
  end if;

  if requested_order_id is null then
    insert into public.orders (
      client_id, customer_id, model_name, model_number, colors, color_names, sizes,
      original_total_pieces, total_pieces, delivered_pieces, price_per_piece, paid_amount, expected_delivery_date, model_image_url, model_image_url_2, priority,
      production_type, work_stages, pricing_mode, stage_prices, color_size_distribution, operational_expenses, client_model_code, status
    )
    values (
      matched_client_id, matched_customer_id, resolved_model_name,
      coalesce(trim(requested_model_number), ''),
      coalesce(trim(requested_colors), ''), normalized_color_names, coalesce(trim(requested_sizes), ''),
      requested_original_quantity, requested_quantity, requested_delivered_pieces,
      requested_price_per_piece, requested_paid_amount, requested_expected_delivery_date, requested_model_image_url, requested_model_image_url_2,
      trim(requested_priority), requested_production_type, requested_work_stages, requested_pricing_mode,
      requested_stage_prices, requested_color_size_distribution, requested_operational_expenses,
      trim(coalesce(requested_client_model_code, '')), trim(requested_status)
    )
    returning id into saved_order_id;
    if requested_production_type = 'ready_sewing' then
      update public.production_stages as stage
      set status = 'مكتمل',
          completed_quantity = stage.target_quantity,
          updated_at = now()
      where stage.order_id = saved_order_id
        and stage.stage_name = any(requested_work_stages)
        and array_position(requested_work_stages, stage.stage_name)
          < array_position(requested_work_stages, requested_initial_stage);

      update public.production_stages
      set status = requested_initial_stage_status,
          completed_quantity = case
            when requested_initial_stage_status = 'مكتمل' then target_quantity
            else completed_quantity
          end,
          updated_at = now()
      where order_id = saved_order_id
        and stage_name = requested_initial_stage;
      if not found then
        raise exception 'The selected direct-entry production stage was not initialized.';
      end if;
    end if;
    if requested_operational_expenses > 0 then
      insert into public.factory_order_expenses (
        order_id, description, amount, created_by
      )
      values (
        saved_order_id, 'مصاريف تشغيل عند إنشاء الموديل',
        requested_operational_expenses, auth.uid()
      );
    end if;
    if requested_delivered_pieces > 0 then
      insert into public.factory_deliveries (
        order_id, customer_id, quantity, price_per_piece,
        expected_delivery_date, delivered_at, legacy_import
      )
      values (
        saved_order_id, matched_customer_id, requested_delivered_pieces,
        requested_price_per_piece, requested_expected_delivery_date, now(), true
      );
      update public.production_stages
      set target_quantity = greatest(target_quantity, requested_delivered_pieces),
          completed_quantity = requested_delivered_pieces
      where order_id = saved_order_id
        and stage_name = 'delivery';
    end if;
    update public.production_stages
    set fabric = nullif(trim(requested_fabric), ''),
        line_name = nullif(trim(requested_line_name), '')
    where order_id = saved_order_id;
  else
    select customer_id, price_per_piece, status, total_pieces, original_total_pieces, workflow_archived_at,
      work_stages
      into current_customer_id, current_price_per_piece, current_status, current_total_pieces,
        current_original_total_pieces, current_workflow_archived_at, current_work_stages
    from public.orders
    where id = requested_order_id
    for update;
    if not found then
      raise exception 'Factory order not found.';
    end if;
    if current_customer_id is not null and current_customer_id is distinct from matched_customer_id then
      raise exception 'An existing factory order cannot be reassigned to another customer.';
    end if;
    -- Accept only canonical units plus legacy values that are normalized below.
    if exists (
      select 1 from public.orders
      where id = requested_order_id
        and archived_at is not null
    ) then
      raise exception 'Archived factory orders cannot be edited.';
    end if;
    if current_workflow_archived_at is not null then
      raise exception 'Operationally archived factory orders cannot be edited.';
    end if;
    if current_status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
       and requested_status is distinct from current_status then
      raise exception 'A delivered factory order must remain closed.';
    end if;
    if current_status is distinct from requested_status
       and requested_status in (
         'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة', 'جاري التشطيب', 'تم التشطيب',
         'جاري المكواة', 'تم الكي', 'جاري الطباعة', 'تمت الطباعة',
         'جاري التكييس', 'تم التكييس', 'جاري الفرز', 'تم الفرز', 'مكتمل', 'جاهز للتسليم'
       ) then
      raise exception 'Use the production workflow controls to move an order into sewing or finishing.';
    end if;
    if current_status is distinct from requested_status
       and exists (
         select 1
         from unnest(current_work_stages) as selected_stage(stage_name)
         where selected_stage.stage_name not in (
           'cutting', 'sewing', 'finishing', 'ironing', 'printing', 'packaging', 'sorting'
         )
           and current_status in (
             'جاري ' || selected_stage.stage_name,
             'تم ' || selected_stage.stage_name
           )
       ) then
      raise exception 'Production workflow statuses can only be changed through their stage controls.';
    end if;
    if current_status is distinct from requested_status
        and exists (
          select 1
          from unnest(requested_work_stages) as selected_stage(stage_name)
          where selected_stage.stage_name not in (
            'cutting', 'sewing', 'finishing', 'ironing', 'printing', 'packaging', 'sorting'
          )
            and requested_status in (
              'جاري ' || selected_stage.stage_name,
              'تم ' || selected_stage.stage_name
            )
        ) then
       raise exception 'Production workflow statuses can only be changed through their stage controls.';
    end if;
    if current_status in (
      'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة', 'جاري التشطيب', 'تم التشطيب',
      'جاري المكواة', 'تم الكي', 'جاري الطباعة', 'تمت الطباعة',
      'جاري التكييس', 'تم التكييس', 'جاري الفرز', 'تم الفرز', 'مكتمل', 'جاهز للتسليم'
    )
       and requested_status is distinct from current_status then
      raise exception 'Production workflow statuses can only be changed through their stage controls.';
    end if;
    if (requested_quantity is distinct from current_total_pieces
        or requested_original_quantity is distinct from current_original_total_pieces)
       and (
         current_status in (
           'قيد الفرش', 'تم الفرش', 'جاهز للقص', 'تم القص',
           'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة',
           'جاري التشطيب', 'تم التشطيب', 'جاري المكواة', 'تم الكي',
           'جاري الطباعة', 'تمت الطباعة', 'جاري التكييس', 'تم التكييس',
           'جاري الفرز', 'تم الفرز', 'مكتمل', 'جاهز للتسليم'
         )
         or exists (
           select 1
           from public.production_stages as stage
           where stage.order_id = requested_order_id
             and stage.stage_name <> 'delivery'
             and (
               stage.completed_quantity > 0
               or stage.status not in ('معلق', 'قيد الانتظار', 'بانتظار')
             )
         )
       ) then
      raise exception 'Model quantities cannot be changed after production has started.';
    end if;
    if exists (
      select 1 from public.orders
      where id = requested_order_id
        and delivered_pieces <> requested_delivered_pieces
    ) then
      raise exception 'Record deliveries through the delivery workflow; delivered totals cannot be edited.';
    end if;
    if exists (
      select 1
      from public.production_stages as stage
      where stage.order_id = requested_order_id
        and stage.stage_name <> 'delivery'
        and not (stage.stage_name = any(requested_work_stages))
        and (
          stage.completed_quantity > 0
          or stage.status not in ('معلق', 'قيد الانتظار')
          or stage.worker_id is not null
          or nullif(trim(coalesce(stage.worker_name, '')), '') is not null
          or nullif(trim(coalesce(stage.cutter_name, '')), '') is not null
          or nullif(trim(coalesce(stage.fabric, '')), '') is not null
          or stage.fabric_id is not null
          or stage.layer_count > 0
          or stage.bolt_count > 0
          or stage.fabric_quantity > 0
          or stage.technical_notes <> ''
        )
    ) then
      raise exception 'A work section with recorded production activity cannot be removed from the order.';
    end if;
    update public.production_stages
    set target_quantity = case
      when stage_name = 'delivery' then greatest(requested_quantity, requested_delivered_pieces)
      else requested_quantity
    end,
        completed_quantity = case
      when stage_name = 'delivery' then requested_delivered_pieces
          else least(completed_quantity, requested_quantity)
        end,
        line_name = nullif(trim(requested_line_name), '')
    where order_id = requested_order_id;
    update public.orders
    set client_id = matched_client_id,
        customer_id = matched_customer_id,
        model_name = resolved_model_name,
        model_number = coalesce(trim(requested_model_number), ''),
        colors = coalesce(trim(requested_colors), ''),
        color_names = normalized_color_names,
        sizes = coalesce(trim(requested_sizes), ''),
        original_total_pieces = requested_original_quantity,
        total_pieces = requested_quantity,
        delivered_pieces = requested_delivered_pieces,
        price_per_piece = requested_price_per_piece,
        paid_amount = requested_paid_amount,
        expected_delivery_date = requested_expected_delivery_date,
        model_image_url = requested_model_image_url,
        model_image_url_2 = requested_model_image_url_2,
        priority = trim(requested_priority),
        production_type = requested_production_type,
        work_stages = requested_work_stages,
        pricing_mode = requested_pricing_mode,
        stage_prices = requested_stage_prices,
        color_size_distribution = requested_color_size_distribution,
        operational_expenses = requested_operational_expenses,
        client_model_code = trim(coalesce(requested_client_model_code, '')),
        status = trim(requested_status)
    where id = requested_order_id;
    insert into public.production_stages (order_id, stage_name, target_quantity)
    select distinct requested_order_id, selected_stage.stage_name, requested_quantity
    from unnest(requested_work_stages || array['delivery']::text[]) as selected_stage(stage_name)
    where not exists (
      select 1
      from public.production_stages as existing_stage
      where existing_stage.order_id = requested_order_id
        and existing_stage.stage_name = selected_stage.stage_name
    );
    delete from public.production_stages as stage
    where stage.order_id = requested_order_id
      and stage.stage_name <> 'delivery'
      and not (stage.stage_name = any(requested_work_stages));
    if current_price_per_piece is distinct from requested_price_per_piece then
      update public.factory_deliveries
      set price_per_piece = requested_price_per_piece
      where order_id = requested_order_id;
    end if;
    saved_order_id := requested_order_id;
  end if;

  if requested_operational_expenses > 0 then
    update public.factory_cash_transactions
    set description = concat_ws(' · ', resolved_model_name, nullif(trim(coalesce(requested_model_number, '')), '')),
        amount = requested_operational_expenses
    where order_id = saved_order_id
      and order_expense_id is null;
    if not found then
      insert into public.factory_cash_transactions (
        order_id, direction, category, description, amount, payment_method, occurred_at, created_by
      )
      values (
        saved_order_id,
        'expense',
        'مصاريف تشغيل الموديل',
        concat_ws(' · ', resolved_model_name, nullif(trim(coalesce(requested_model_number, '')), '')),
        requested_operational_expenses,
        'نقدي',
        now(),
        auth.uid()
      );
    end if;
  else
    delete from public.factory_cash_transactions
    where order_id = saved_order_id
      and order_expense_id is null;
  end if;

  return saved_order_id;
end;
$$;

create or replace function public.admin_update_factory_order_stage_status(
  requested_order_id uuid,
  requested_status text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  target_stage_name text;
  target_completed boolean;
  earlier_stage record;
  next_stage_name text;
  target_stage_position bigint;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update additional production stages.';
  end if;
  if requested_order_id is null or requested_status is null then
    raise exception 'Choose an order and a valid production status.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found
     or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status = 'تم التسليم' then
    raise exception 'This order is closed or unavailable for production updates.';
  end if;

  select selected_stage.stage_name,
         requested_status = case selected_stage.stage_name
           when 'finishing' then 'تم التشطيب'
           when 'ironing' then 'تم الكي'
           when 'printing' then 'تمت الطباعة'
           when 'packaging' then 'تم التكييس'
           when 'sorting' then 'تم الفرز'
           else 'تم ' || selected_stage.stage_name
         end
    into target_stage_name, target_completed
  from unnest(current_order.work_stages) with ordinality as selected_stage(stage_name, position)
  where selected_stage.stage_name not in ('cutting', 'sewing')
    and requested_status in (
      case selected_stage.stage_name
        when 'finishing' then 'جاري التشطيب'
        when 'ironing' then 'جاري المكواة'
        when 'printing' then 'جاري الطباعة'
        when 'packaging' then 'جاري التكييس'
        when 'sorting' then 'جاري الفرز'
        else 'جاري ' || selected_stage.stage_name
      end,
      case selected_stage.stage_name
        when 'finishing' then 'تم التشطيب'
        when 'ironing' then 'تم الكي'
        when 'printing' then 'تمت الطباعة'
        when 'packaging' then 'تم التكييس'
        when 'sorting' then 'تم الفرز'
        else 'تم ' || selected_stage.stage_name
      end
    )
  order by selected_stage.position
  limit 1;

  if target_stage_name is not null then
    if current_order.work_stages @> array['sewing']::text[] then
      if current_order.status not in (
        'تمت الخياطة', 'مكتمل', 'جاري التشطيب', 'تم التشطيب',
        'جاري المكواة', 'تم الكي', 'جاري الطباعة', 'تمت الطباعة',
        'جاري التكييس', 'تم التكييس', 'جاري الفرز', 'تم الفرز'
      )
      and not exists (
        select 1
        from unnest(current_order.work_stages) as selected_stage(stage_name)
        where selected_stage.stage_name not in ('cutting', 'sewing')
          and current_order.status in (
            'جاري ' || selected_stage.stage_name,
            'تم ' || selected_stage.stage_name
          )
      ) then
        raise exception 'Complete sewing before updating an additional production stage.';
      end if;
    elsif current_order.work_stages @> array['cutting']::text[]
      and current_order.status not in ('تم القص', 'مكتمل')
      and not exists (
        select 1
        from unnest(current_order.work_stages) as selected_stage(stage_name)
        where selected_stage.stage_name not in ('cutting', 'sewing')
          and current_order.status in (
            'جاري ' || selected_stage.stage_name,
            'تم ' || selected_stage.stage_name
          )
      ) then
      raise exception 'Complete cutting before updating an additional production stage.';
    end if;

    for earlier_stage in
      select selected_stage.stage_name
      from unnest(current_order.work_stages) with ordinality as selected_stage(stage_name, position)
      where selected_stage.stage_name not in ('cutting', 'sewing')
        and selected_stage.position < (
          select selected_stage_target.position
          from unnest(current_order.work_stages) with ordinality as selected_stage_target(stage_name, position)
          where selected_stage_target.stage_name = target_stage_name
        )
    loop
      if not exists (
        select 1
        from public.production_stages
        where order_id = requested_order_id
          and stage_name = earlier_stage.stage_name
          and status = 'مكتمل'
      ) then
        raise exception 'Complete the earlier additional production stages first.';
      end if;
    end loop;

    update public.production_stages
    set status = case when target_completed then 'مكتمل' else 'قيد التنفيذ' end,
        completed_quantity = case
          when target_completed then target_quantity
          else least(completed_quantity, target_quantity)
        end,
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = target_stage_name;
    if not found then
      raise exception 'The selected additional production stage was not initialized.';
    end if;

    if target_completed then
      select selected_stage.position
        into target_stage_position
      from unnest(current_order.work_stages) with ordinality as selected_stage(stage_name, position)
      where selected_stage.stage_name = target_stage_name;

      select selected_stage.stage_name
        into next_stage_name
      from unnest(current_order.work_stages) with ordinality as selected_stage(stage_name, position)
      where selected_stage.stage_name not in ('cutting', 'sewing')
        and selected_stage.position > target_stage_position
        and exists (
          select 1
          from public.production_stages as next_stage
          where next_stage.order_id = requested_order_id
            and next_stage.stage_name = selected_stage.stage_name
            and next_stage.status <> 'مكتمل'
        )
      order by selected_stage.position
      limit 1;

      if next_stage_name is null then
        update public.orders
        set status = 'جاهز للتسليم'
        where id = requested_order_id;
        update public.production_stages
        set status = 'جاهز للتسليم',
            updated_at = now()
        where order_id = requested_order_id
          and stage_name = 'delivery';
      else
        update public.production_stages
        set status = 'قيد التنفيذ',
            updated_at = now()
        where order_id = requested_order_id
          and stage_name = next_stage_name;
        update public.orders
        set status = case next_stage_name
          when 'finishing' then 'جاري التشطيب'
          when 'ironing' then 'جاري المكواة'
          when 'printing' then 'جاري الطباعة'
          when 'packaging' then 'جاري التكييس'
          when 'sorting' then 'جاري الفرز'
          else 'جاري ' || next_stage_name
        end
        where id = requested_order_id;
      end if;
    else
      update public.orders
      set status = requested_status
      where id = requested_order_id;
    end if;
    return;
  end if;

  if requested_status = 'جاهز للتسليم' then
    if current_order.work_stages @> array['sewing']::text[] then
      if not exists (
        select 1
        from public.production_stages
        where order_id = requested_order_id
          and stage_name = 'sewing'
          and status = 'مكتمل'
      ) then
        raise exception 'Finish sewing before marking the order ready for delivery.';
      end if;
    elsif current_order.work_stages @> array['cutting']::text[]
      and not exists (
        select 1
        from public.production_stages
        where order_id = requested_order_id
          and stage_name = 'cutting'
          and status = 'مكتمل'
      ) then
      raise exception 'Finish cutting before marking the order ready for delivery.';
    end if;
    if exists (
      select 1
      from unnest(current_order.work_stages) as selected_stage(stage_name)
      where selected_stage.stage_name not in ('cutting', 'sewing')
        and not exists (
          select 1
          from public.production_stages
          where order_id = requested_order_id
            and stage_name = selected_stage.stage_name
            and status = 'مكتمل'
        )
    ) then
      raise exception 'Complete all selected additional production stages before delivery.';
    end if;
    update public.orders
    set status = 'جاهز للتسليم'
    where id = requested_order_id;
    update public.production_stages
    set status = 'جاهز للتسليم',
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = 'delivery';
    return;
  end if;

  raise exception 'The requested status is not an admin-manageable production stage.';
end;
$$;

create or replace function public.admin_update_factory_order_metadata(
  requested_order_id uuid,
  requested_model_type text,
  requested_cutting_mode text,
  requested_set_pricing_mode text,
  requested_tshirt_price numeric,
  requested_pants_price numeric,
  requested_component_quantities jsonb,
  requested_delivered_components jsonb
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update factory model metadata.';
  end if;
  if requested_order_id is null
     or requested_model_type is null
     or requested_model_type not in ('single_tshirt', 'single_pants', 'set')
     or requested_cutting_mode is null
     or requested_cutting_mode not in ('shared', 'separate')
     or requested_set_pricing_mode is null
     or requested_set_pricing_mode not in ('set', 'components')
     or requested_tshirt_price is null
     or requested_tshirt_price < 0
     or requested_pants_price is null
     or requested_pants_price < 0
     or requested_component_quantities is null
     or jsonb_typeof(requested_component_quantities) <> 'object'
     or requested_delivered_components is null
     or jsonb_typeof(requested_delivered_components) <> 'object' then
    raise exception 'Invalid factory model metadata.';
  end if;

  update public.orders
  set model_type = requested_model_type,
      cutting_mode = requested_cutting_mode,
      set_pricing_mode = requested_set_pricing_mode,
      tshirt_price = requested_tshirt_price,
      pants_price = requested_pants_price,
      component_quantities = requested_component_quantities,
      delivered_components = requested_delivered_components
  where id = requested_order_id
    and archived_at is null;
  if not found then
    raise exception 'Factory order not found or archived.';
  end if;
end;
$$;

create or replace function public.admin_set_factory_order_status(
  requested_order_id uuid,
  requested_status text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  normalized_status text;
  target_stage_name text;
  target_stage_status text;
  target_stage_position integer;
  selected_stage record;
  target_completed boolean;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can change factory order statuses.';
  end if;
  if requested_order_id is null or requested_status is null then
    raise exception 'Choose an order and a valid production status.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found
     or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status = 'تم التسليم'
     or current_order.delivered_pieces > 0 then
    raise exception 'Delivered, closed, or unavailable orders cannot have their production status changed.';
  end if;

  normalized_status := case requested_status
    when 'مكتمل' then 'تمت الخياطة'
    else requested_status
  end;

  if normalized_status = 'قيد الانتظار' then
    target_stage_name := null;
  elsif normalized_status in ('قيد الفرش', 'تم الفرش', 'جاهز للقص') then
    if not (current_order.work_stages @> array['cutting']::text[]) then
      raise exception 'The selected order has no cutting stage.';
    end if;
    target_stage_name := 'cutting';
    target_stage_status := normalized_status;
  elsif normalized_status = 'تم القص' then
    if not (current_order.work_stages @> array['cutting']::text[]) then
      raise exception 'The selected order has no cutting stage.';
    end if;
    if current_order.work_stages @> array['sewing']::text[] then
      target_stage_name := 'sewing';
      target_stage_status := 'متاح للخياطة';
      normalized_status := 'في انتظار الخياطة';
    else
      target_stage_name := 'cutting';
      target_stage_status := 'مكتمل';
    end if;
  elsif normalized_status = 'في انتظار الخياطة' then
    if not (current_order.work_stages @> array['sewing']::text[]) then
      raise exception 'The selected order has no sewing stage.';
    end if;
    target_stage_name := 'sewing';
    target_stage_status := 'متاح للخياطة';
  elsif normalized_status = 'جاري الخياطة' then
    if not (current_order.work_stages @> array['sewing']::text[]) then
      raise exception 'The selected order has no sewing stage.';
    end if;
    target_stage_name := 'sewing';
    target_stage_status := 'قيد الخياطة';
  elsif normalized_status = 'تمت الخياطة' then
    if not (current_order.work_stages @> array['sewing']::text[]) then
      raise exception 'The selected order has no sewing stage.';
    end if;
    target_stage_name := 'sewing';
    target_stage_status := 'مكتمل';
  elsif normalized_status = 'جاهز للتسليم' then
    target_stage_name := null;
  else
    select stage.stage_name,
           requested_status in (
             case stage.stage_name
               when 'finishing' then 'تم التشطيب'
               when 'ironing' then 'تم الكي'
               when 'printing' then 'تمت الطباعة'
               when 'packaging' then 'تم التكييس'
               when 'sorting' then 'تم الفرز'
               else 'تم ' || stage.stage_name
             end
           )
      into target_stage_name, target_completed
    from unnest(current_order.work_stages) with ordinality as stage(stage_name, position)
    where stage.stage_name not in ('cutting', 'sewing')
      and requested_status in (
        case stage.stage_name
          when 'finishing' then 'جاري التشطيب'
          when 'ironing' then 'جاري المكواة'
          when 'printing' then 'جاري الطباعة'
          when 'packaging' then 'جاري التكييس'
          when 'sorting' then 'جاري الفرز'
          else 'جاري ' || stage.stage_name
        end,
        case stage.stage_name
          when 'finishing' then 'تم التشطيب'
          when 'ironing' then 'تم الكي'
          when 'printing' then 'تمت الطباعة'
          when 'packaging' then 'تم التكييس'
          when 'sorting' then 'تم الفرز'
          else 'تم ' || stage.stage_name
        end
      )
    order by stage.position
    limit 1;

    if target_stage_name is null then
      raise exception 'The requested status is not available for this order.';
    end if;
    target_stage_status := case when target_completed then 'مكتمل' else 'قيد التنفيذ' end;
  end if;

  if normalized_status = 'جاهز للتسليم' then
    if current_order.total_pieces <= 0 then
      raise exception 'Record the actual order quantity before marking it ready for delivery.';
    end if;
    update public.production_stages
    set status = 'مكتمل',
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = any(current_order.work_stages);
    update public.production_stages
    set status = 'جاهز للتسليم',
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = 'delivery';
  elsif normalized_status = 'قيد الانتظار' then
    update public.production_stages
    set status = 'معلق',
        updated_at = now()
    where order_id = requested_order_id;
  else
    target_stage_position := array_position(current_order.work_stages, target_stage_name);
    for selected_stage in
      select stage_name, position
      from unnest(current_order.work_stages) with ordinality as stage(stage_name, position)
    loop
      update public.production_stages
      set status = case
            when selected_stage.position < target_stage_position then 'مكتمل'
            when selected_stage.position = target_stage_position then target_stage_status
            else 'معلق'
          end,
          updated_at = now()
      where order_id = requested_order_id
        and stage_name = selected_stage.stage_name;
    end loop;
    update public.production_stages
    set status = 'معلق',
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = 'delivery';
  end if;

  update public.orders
  set status = normalized_status
  where id = requested_order_id;
end;
$$;



do $$
declare
  existing_policy record;
begin
  for existing_policy in
    select tablename, policyname
    from pg_policies
    where schemaname = 'public'
      and tablename in ('users', 'orders', 'production_stages')
  loop
    execute format(
      'drop policy if exists %I on public.%I',
      existing_policy.policyname,
      existing_policy.tablename
    );
  end loop;
end;
$$;

create or replace function public.has_active_factory_role(allowed_roles text[])
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.users
    where id = auth.uid()
      and status = 'active'
      and role = any(allowed_roles)
  );
$$;

create or replace function public.owns_factory_client_profile(requested_customer_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.factory_clients
    where id = requested_customer_id
      and user_id = auth.uid()
  );
$$;

-- Flexible application records keep evolving optional fields in JSONB so
-- ordinary UI field additions do not require new SQL columns.
create table if not exists public.factory_records (
  id uuid primary key default gen_random_uuid(),
  collection text not null check (length(trim(collection)) > 0),
  owner_id uuid references auth.users (id) on delete set null,
  payload jsonb not null default '{}'::jsonb check (jsonb_typeof(payload) = 'object'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.factory_cash_transactions (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid references public.factory_clients (id) on delete set null,
  order_id uuid references public.orders (id) on delete set null,
  order_expense_id uuid,
  direction text not null check (direction in ('income', 'expense')),
  category text not null check (length(trim(category)) between 1 and 120),
  description text not null default '',
  amount numeric(14, 2) not null check (amount > 0),
  payment_method text not null default 'غير محدد',
  occurred_at timestamptz not null default now(),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

alter table public.factory_cash_transactions
  add column if not exists customer_id uuid references public.factory_clients (id) on delete set null,
  add column if not exists order_id uuid references public.orders (id) on delete set null,
  add column if not exists order_expense_id uuid;

create index if not exists factory_cash_transactions_date_idx
  on public.factory_cash_transactions (occurred_at desc);
create index if not exists factory_cash_transactions_customer_date_idx
  on public.factory_cash_transactions (customer_id, occurred_at desc)
  where customer_id is not null;
create table if not exists public.factory_order_expenses (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id) on delete cascade,
  description text not null check (length(trim(description)) between 1 and 240),
  amount numeric(14, 2) not null check (amount > 0),
  expense_type text not null default 'customer_cash',
  is_legacy boolean not null default false,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

create table if not exists public.factory_brand_accounts (
  id smallint primary key default 1 check (id = 1),
  updated_at timestamptz not null default now()
);
insert into public.factory_brand_accounts (id)
values (1)
on conflict (id) do nothing;

create table if not exists public.factory_brand_models (
  id uuid primary key default gen_random_uuid(),
  model_name text not null check (length(trim(model_name)) between 1 and 160),
  model_code text not null default '' check (length(model_code) <= 120),
  model_serial bigint,
  production_quantity integer not null default 0 check (production_quantity >= 0),
  sewing_wage_per_piece numeric(12, 2) not null default 0 check (sewing_wage_per_piece >= 0),
  selling_price_per_piece numeric(12, 2) not null default 0 check (selling_price_per_piece >= 0),
  fabric_item_id uuid,
  fabric_quantity_per_piece numeric(14, 4) not null default 0 check (fabric_quantity_per_piece >= 0),
  fabric_waste_percent numeric(5, 2) not null default 4 check (fabric_waste_percent between 0 and 100),
  fabric_planned_quantity numeric(14, 3) not null default 0 check (fabric_planned_quantity >= 0),
  fabric_unit_cost numeric(14, 4) not null default 0 check (fabric_unit_cost >= 0),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.factory_brand_models
  add column if not exists model_serial bigint,
  add column if not exists fabric_item_id uuid,
  add column if not exists fabric_quantity_per_piece numeric(14, 4) not null default 0,
  add column if not exists fabric_waste_percent numeric(5, 2) not null default 4,
  add column if not exists fabric_planned_quantity numeric(14, 3) not null default 0,
  add column if not exists fabric_unit_cost numeric(14, 4) not null default 0,
  add column if not exists production_status text not null default 'planned',
  add column if not exists current_assignee text not null default '',
  add column if not exists status_notes text not null default '';
do $$
declare
  model_record record;
  allocated_serial bigint;
  highest_serial bigint;
begin
  for model_record in
    select id
    from public.factory_brand_models
    where model_serial is null or model_code !~ '^M-[0-9]+$'
    order by created_at, id
    for update
  loop
    perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));
    allocated_serial := nextval('public.factory_model_serial_seq');
    update public.factory_brand_models
    set model_serial = allocated_serial,
        model_code = concat('M-', allocated_serial)
    where id = model_record.id;
  end loop;
  select greatest(
    coalesce((select max(model_serial) from public.orders
              where factory_model_catalog_id is null and parent_order_id is null), 0),
    coalesce((select max(model_serial) from public.factory_model_catalog), 0),
    coalesce((select max(model_serial) from public.factory_brand_models), 0),
    coalesce((select last_value from public.factory_model_serial_seq), 0)
  )
  into highest_serial;
  if highest_serial > 0 then
    perform setval('public.factory_model_serial_seq', highest_serial, true);
  end if;
end;
$$;
alter table public.factory_brand_models
  alter column model_serial set not null;
create unique index if not exists factory_brand_models_model_serial_idx
  on public.factory_brand_models (model_serial);
create unique index if not exists factory_brand_models_model_code_idx
  on public.factory_brand_models (model_code);
alter table public.factory_brand_models
  drop constraint if exists factory_brand_models_fabric_quantity_per_piece_check,
  add constraint factory_brand_models_fabric_quantity_per_piece_check
    check (fabric_quantity_per_piece >= 0),
  drop constraint if exists factory_brand_models_fabric_waste_percent_check,
  add constraint factory_brand_models_fabric_waste_percent_check
    check (fabric_waste_percent between 0 and 100),
  drop constraint if exists factory_brand_models_fabric_planned_quantity_check,
  add constraint factory_brand_models_fabric_planned_quantity_check
    check (fabric_planned_quantity >= 0),
  drop constraint if exists factory_brand_models_fabric_unit_cost_check,
  add constraint factory_brand_models_fabric_unit_cost_check
    check (fabric_unit_cost >= 0);
alter table public.factory_brand_models
  alter column production_quantity set default 0,
  drop constraint if exists factory_brand_models_production_quantity_check,
  add constraint factory_brand_models_production_quantity_check
    check (production_quantity >= 0);
alter table public.factory_brand_models
  drop constraint if exists factory_brand_models_production_status_check,
  add constraint factory_brand_models_production_status_check
    check (production_status in ('planned', 'cutting', 'dyeing', 'printing', 'sewing', 'embroidery', 'eyelet', 'ready', 'finished'));

create table if not exists public.factory_brand_model_components (
  id uuid primary key default gen_random_uuid(),
  model_id uuid not null references public.factory_brand_models (id) on delete cascade,
  component_order smallint not null check (component_order between 1 and 2),
  component_name text not null check (length(trim(component_name)) between 1 and 120),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  unique (model_id, component_order),
  unique (model_id, component_name)
);
insert into public.factory_brand_model_components (model_id, component_order, component_name)
select model.id, 1, 'الموديل'
from public.factory_brand_models model
where not exists (
  select 1 from public.factory_brand_model_components component
  where component.model_id = model.id
);
create index if not exists factory_brand_model_components_model_idx
  on public.factory_brand_model_components (model_id, component_order);

create table if not exists public.factory_brand_inventory_items (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 1 and 160),
  category text not null check (category in ('fabric', 'accessory', 'printing', 'embroidery', 'other')),
  unit text not null check (length(trim(unit)) between 1 and 40),
  fabric_type text not null default 'fabric',
  color text not null default '',
  package_count numeric(14, 3) not null default 0 check (package_count >= 0),
  quantity_available numeric(14, 3) not null default 0 check (quantity_available >= 0),
  unit_cost numeric(14, 4) not null default 0 check (unit_cost >= 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.factory_brand_inventory_items
  add column if not exists fabric_type text not null default 'fabric',
  add column if not exists color text not null default '',
  add column if not exists package_count numeric(14, 3) not null default 0;
alter table public.factory_brand_inventory_items
  drop constraint if exists factory_brand_inventory_items_category_check,
  add constraint factory_brand_inventory_items_category_check
    check (category in ('fabric', 'accessory', 'printing', 'embroidery', 'eyelet', 'other'));
alter table public.factory_brand_inventory_items
  drop constraint if exists factory_brand_inventory_items_fabric_type_check,
  add constraint factory_brand_inventory_items_fabric_type_check
    check (fabric_type in ('fabric', 'rib'));
alter table public.factory_brand_inventory_items
  drop constraint if exists factory_brand_inventory_items_package_count_check,
  add constraint factory_brand_inventory_items_package_count_check
    check (package_count >= 0);
alter table public.factory_brand_models
  drop constraint if exists factory_brand_models_fabric_item_id_fkey,
  add constraint factory_brand_models_fabric_item_id_fkey
    foreign key (fabric_item_id) references public.factory_brand_inventory_items (id) on delete set null;
create index if not exists factory_brand_inventory_name_idx
  on public.factory_brand_inventory_items (category, name);

create table if not exists public.factory_brand_model_materials (
  id uuid primary key default gen_random_uuid(),
  model_id uuid not null references public.factory_brand_models (id) on delete cascade,
  inventory_item_id uuid not null references public.factory_brand_inventory_items (id) on delete restrict,
  item_name text not null,
  unit text not null,
  quantity_used numeric(14, 3) not null check (quantity_used > 0),
  unit_cost numeric(14, 4) not null check (unit_cost >= 0),
  inventory_category text not null default 'accessory',
  installation_cost numeric(14, 2) not null default 0 check (installation_cost >= 0),
  created_at timestamptz not null default now()
);
alter table public.factory_brand_model_materials
  add column if not exists inventory_category text not null default 'accessory',
  add column if not exists installation_cost numeric(14, 2) not null default 0;
update public.factory_brand_model_materials material
set inventory_category = case
  when item.category = 'fabric' then 'rib'
  else item.category
end
from public.factory_brand_inventory_items item
where item.id = material.inventory_item_id
  and item.category in ('accessory', 'printing', 'embroidery', 'eyelet', 'other', 'fabric');
alter table public.factory_brand_model_materials
  drop constraint if exists factory_brand_model_materials_inventory_category_check,
  add constraint factory_brand_model_materials_inventory_category_check
    check (inventory_category in ('accessory', 'printing', 'embroidery', 'eyelet', 'other', 'rib'));
create index if not exists factory_brand_model_materials_model_idx
  on public.factory_brand_model_materials (model_id);

create table if not exists public.factory_brand_cash_transactions (
  id uuid primary key default gen_random_uuid(),
  direction text not null check (direction in ('income', 'expense')),
  transaction_type text not null check (transaction_type in ('opening_capital', 'operating_expense', 'inventory_purchase', 'sewing_transfer')),
  category text not null check (length(trim(category)) between 1 and 120),
  description text not null default '',
  amount numeric(14, 2) not null check (amount > 0),
  model_id uuid references public.factory_brand_models (id) on delete set null,
  inventory_item_id uuid references public.factory_brand_inventory_items (id) on delete set null,
  reference_id uuid,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
create unique index if not exists factory_brand_cash_reference_idx
  on public.factory_brand_cash_transactions (transaction_type, reference_id)
  where reference_id is not null;
create index if not exists factory_brand_cash_created_idx
  on public.factory_brand_cash_transactions (created_at desc);

create table if not exists public.factory_brand_inventory_transactions (
  id uuid primary key default gen_random_uuid(),
  inventory_item_id uuid not null references public.factory_brand_inventory_items (id) on delete restrict,
  model_id uuid references public.factory_brand_models (id) on delete set null,
  transaction_type text not null check (transaction_type in ('receipt', 'model_consumption')),
  quantity numeric(14, 3) not null check (quantity > 0),
  unit_cost numeric(14, 4) not null check (unit_cost >= 0),
  description text not null default '',
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists factory_brand_inventory_transactions_item_idx
  on public.factory_brand_inventory_transactions (inventory_item_id, created_at desc);

create table if not exists public.factory_brand_sewing_transfers (
  id uuid primary key default gen_random_uuid(),
  amount numeric(14, 2) not null check (amount > 0),
  description text not null default '',
  status text not null default 'pending' check (status in ('pending', 'confirmed', 'rejected')),
  requested_by uuid references auth.users (id) on delete set null,
  confirmed_by uuid references auth.users (id) on delete set null,
  factory_cash_transaction_id uuid references public.factory_cash_transactions (id) on delete set null,
  created_at timestamptz not null default now(),
  confirmed_at timestamptz
);
create index if not exists factory_brand_sewing_transfers_status_idx
  on public.factory_brand_sewing_transfers (status, created_at desc);

create table if not exists public.factory_brand_cutting_records (
  id uuid primary key default gen_random_uuid(),
  model_id uuid not null references public.factory_brand_models (id) on delete cascade,
  component_id uuid references public.factory_brand_model_components (id) on delete restrict,
  fabric_item_id uuid not null references public.factory_brand_inventory_items (id) on delete restrict,
  quantity integer not null check (quantity > 0),
  size_breakdown jsonb not null check (jsonb_typeof(size_breakdown) = 'object'),
  fabric_quantity numeric(14, 3) not null check (fabric_quantity > 0),
  fabric_unit_cost numeric(14, 4) not null check (fabric_unit_cost >= 0),
  cutter_name text not null check (length(trim(cutter_name)) between 1 and 120),
  notes text not null default '',
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.factory_brand_cutting_records
  add column if not exists component_id uuid references public.factory_brand_model_components (id) on delete restrict;
update public.factory_brand_cutting_records cutting
set component_id = component.id
from public.factory_brand_model_components component
where cutting.component_id is null
  and component.model_id = cutting.model_id
  and component.component_order = 1;
alter table public.factory_brand_cutting_records
  alter column component_id set not null;
create index if not exists factory_brand_cutting_records_component_idx
  on public.factory_brand_cutting_records (component_id, created_at desc);
create index if not exists factory_brand_cutting_model_idx
  on public.factory_brand_cutting_records (model_id, created_at desc);

create table if not exists public.factory_brand_work_assignments (
  id uuid primary key default gen_random_uuid(),
  model_id uuid not null references public.factory_brand_models (id) on delete cascade,
  process_type text not null check (process_type in ('dyeing', 'printing', 'sewing', 'embroidery', 'eyelet')),
  contractor_name text not null check (length(trim(contractor_name)) between 1 and 160),
  quantity integer not null check (quantity > 0),
  total_amount numeric(14, 2) not null check (total_amount > 0),
  status text not null default 'assigned' check (status in ('assigned', 'in_progress', 'completed')),
  notes text not null default '',
  created_by uuid references auth.users (id) on delete set null,
  assigned_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.factory_brand_work_assignments
  drop constraint if exists factory_brand_work_assignments_process_type_check,
  add constraint factory_brand_work_assignments_process_type_check
    check (process_type in ('dyeing', 'printing', 'sewing', 'embroidery', 'eyelet'));
create index if not exists factory_brand_work_assignments_model_idx
  on public.factory_brand_work_assignments (model_id, assigned_at desc);
create index if not exists factory_brand_work_assignments_contractor_idx
  on public.factory_brand_work_assignments (process_type, contractor_name);

create table if not exists public.factory_brand_work_payments (
  id uuid primary key default gen_random_uuid(),
  assignment_id uuid not null references public.factory_brand_work_assignments (id) on delete cascade,
  amount numeric(14, 2) not null check (amount > 0),
  notes text not null default '',
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
create index if not exists factory_brand_work_payments_assignment_idx
  on public.factory_brand_work_payments (assignment_id, created_at desc);

create table if not exists public.factory_brand_fabric_suppliers (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 1 and 160),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
create unique index if not exists factory_brand_fabric_suppliers_name_idx
  on public.factory_brand_fabric_suppliers (lower(trim(name)));

create table if not exists public.factory_brand_fabric_purchases (
  id uuid primary key default gen_random_uuid(),
  inventory_item_id uuid references public.factory_brand_inventory_items (id) on delete restrict,
  supplier_id uuid references public.factory_brand_fabric_suppliers (id) on delete restrict,
  supplier_name text check (length(trim(supplier_name)) between 1 and 160),
  purchase_source text not null default 'supplier',
  fabric_name text not null check (length(trim(fabric_name)) between 1 and 160),
  fabric_type text not null default 'fabric',
  color text not null default '',
  unit text not null default 'متر' check (length(trim(unit)) between 1 and 40),
  quantity numeric(14, 3) not null check (quantity > 0),
  package_count numeric(14, 3) not null default 0 check (package_count >= 0),
  unit_price numeric(14, 4) not null check (unit_price >= 0),
  total_amount numeric(14, 2) not null check (total_amount > 0),
  payment_terms text not null default 'cash',
  first_payment_date date not null default current_date,
  payment_due_date date,
  payment_due_in_days integer,
  notes text not null default '',
  inventory_transaction_id uuid references public.factory_brand_inventory_transactions (id) on delete set null,
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.factory_brand_fabric_purchases
  add column if not exists supplier_id uuid references public.factory_brand_fabric_suppliers (id) on delete restrict,
  add column if not exists purchase_source text not null default 'supplier',
  add column if not exists fabric_type text not null default 'fabric',
  add column if not exists color text not null default '',
  add column if not exists package_count numeric(14, 3) not null default 0,
  add column if not exists payment_terms text not null default 'cash',
  add column if not exists first_payment_date date not null default current_date,
  add column if not exists payment_due_date date,
  add column if not exists payment_due_in_days integer;
insert into public.factory_brand_fabric_suppliers (name)
select distinct on (lower(trim(supplier_name))) trim(supplier_name)
from public.factory_brand_fabric_purchases
where purchase_source = 'supplier'
  and length(trim(supplier_name)) between 1 and 160
order by lower(trim(supplier_name)), trim(supplier_name)
on conflict do nothing;
update public.factory_brand_fabric_purchases purchase
set supplier_id = supplier.id
from public.factory_brand_fabric_suppliers supplier
where purchase.supplier_id is null
  and purchase.purchase_source = 'supplier'
  and lower(trim(supplier.name)) = lower(trim(purchase.supplier_name));
alter table public.factory_brand_fabric_purchases
  alter column inventory_item_id drop not null,
  alter column supplier_id drop not null,
  alter column supplier_name drop not null;
alter table public.factory_brand_fabric_purchases
  drop constraint if exists factory_brand_fabric_purchases_fabric_type_check,
  add constraint factory_brand_fabric_purchases_fabric_type_check
    check (fabric_type in ('fabric', 'rib')),
  drop constraint if exists factory_brand_fabric_purchases_package_count_check,
  add constraint factory_brand_fabric_purchases_package_count_check
    check (package_count >= 0),
  drop constraint if exists factory_brand_fabric_purchases_payment_terms_check,
  add constraint factory_brand_fabric_purchases_payment_terms_check
    check (payment_terms in ('cash', 'credit')),
  drop constraint if exists factory_brand_fabric_purchases_payment_due_in_days_check,
  add constraint factory_brand_fabric_purchases_payment_due_in_days_check
    check (payment_due_in_days is null or payment_due_in_days between 1 and 3650),
  drop constraint if exists factory_brand_fabric_purchases_purchase_source_check,
  add constraint factory_brand_fabric_purchases_purchase_source_check
    check (purchase_source in ('supplier', 'cash_shop')),
  drop constraint if exists factory_brand_fabric_purchases_source_supplier_check,
  add constraint factory_brand_fabric_purchases_source_supplier_check
    check (
      (purchase_source = 'supplier' and supplier_id is not null
        and supplier_name is not null and length(trim(supplier_name)) between 1 and 160)
      or (purchase_source = 'cash_shop' and supplier_id is null
        and (supplier_name is null or length(trim(supplier_name)) <= 160))
    ),
  drop constraint if exists factory_brand_fabric_purchases_cash_shop_terms_check,
  add constraint factory_brand_fabric_purchases_cash_shop_terms_check
    check (purchase_source <> 'cash_shop' or payment_terms = 'cash');
create index if not exists factory_brand_fabric_purchases_supplier_idx
  on public.factory_brand_fabric_purchases (supplier_name, created_at desc);
create index if not exists factory_brand_fabric_purchases_supplier_id_idx
  on public.factory_brand_fabric_purchases (supplier_id, created_at desc);

create table if not exists public.factory_brand_fabric_purchase_items (
  id uuid primary key default gen_random_uuid(),
  purchase_id uuid not null references public.factory_brand_fabric_purchases (id) on delete cascade,
  line_number integer not null check (line_number between 1 and 100),
  inventory_item_id uuid not null references public.factory_brand_inventory_items (id) on delete restrict,
  fabric_name text not null check (length(trim(fabric_name)) between 1 and 160),
  fabric_type text not null check (fabric_type in ('fabric', 'rib')),
  color text not null default '' check (length(trim(color)) <= 80),
  unit text not null check (length(trim(unit)) between 1 and 40),
  quantity numeric(14, 3) not null check (quantity > 0),
  package_count numeric(14, 3) not null default 0 check (package_count >= 0),
  unit_price numeric(14, 4) not null check (unit_price >= 0),
  total_amount numeric(14, 2) not null check (total_amount > 0),
  inventory_transaction_id uuid references public.factory_brand_inventory_transactions (id) on delete set null,
  created_at timestamptz not null default now(),
  unique (purchase_id, line_number)
);
insert into public.factory_brand_fabric_purchase_items (
  purchase_id, line_number, inventory_item_id, fabric_name, fabric_type, color, unit,
  quantity, package_count, unit_price, total_amount, inventory_transaction_id, created_at
)
select purchase.id, 1, purchase.inventory_item_id, purchase.fabric_name, purchase.fabric_type,
  purchase.color, purchase.unit, purchase.quantity, purchase.package_count,
  purchase.unit_price, purchase.total_amount, purchase.inventory_transaction_id, purchase.created_at
from public.factory_brand_fabric_purchases purchase
where purchase.inventory_item_id is not null
  and not exists (
    select 1 from public.factory_brand_fabric_purchase_items item
    where item.purchase_id = purchase.id
  );
create index if not exists factory_brand_fabric_purchase_items_purchase_idx
  on public.factory_brand_fabric_purchase_items (purchase_id, line_number);

create table if not exists public.factory_brand_fabric_supplier_payments (
  id uuid primary key default gen_random_uuid(),
  purchase_id uuid not null references public.factory_brand_fabric_purchases (id) on delete cascade,
  amount numeric(14, 2) not null check (amount > 0),
  paid_on date not null default current_date,
  payment_method text not null default 'نقدي',
  notes text not null default '',
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);
alter table public.factory_brand_fabric_supplier_payments
  add column if not exists paid_on date not null default current_date;
create index if not exists factory_brand_fabric_supplier_payments_purchase_idx
  on public.factory_brand_fabric_supplier_payments (purchase_id, created_at desc);
update public.factory_brand_fabric_purchases purchase
set payment_terms = 'credit'
where purchase.payment_terms = 'cash'
  and purchase.total_amount > coalesce((
    select sum(payment.amount)
    from public.factory_brand_fabric_supplier_payments payment
    where payment.purchase_id = purchase.id
  ), 0);

create or replace function public.admin_record_factory_brand_cash_entry(
  requested_entry_type text,
  requested_category text,
  requested_description text,
  requested_amount numeric,
  requested_model_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  transaction_id uuid;
  current_balance numeric;
  pending_reservations numeric;
  entry_direction text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record brand cash entries.';
  end if;
  if requested_entry_type not in ('opening_capital', 'operating_expense')
     or requested_category is null
     or length(trim(requested_category)) not between 1 and 120
     or requested_description is null
     or length(requested_description) > 500
     or requested_amount is null
     or requested_amount <= 0 then
    raise exception 'Invalid brand cash entry.';
  end if;

  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance
  from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0)
    into pending_reservations
  from public.factory_brand_sewing_transfers
  where status = 'pending';

  entry_direction := case when requested_entry_type = 'opening_capital' then 'income' else 'expense' end;
  if entry_direction = 'expense'
     and requested_amount > current_balance - pending_reservations then
    raise exception 'The expense exceeds the available brand liquidity after pending sewing transfers.';
  end if;
  if requested_model_id is not null
     and not exists (select 1 from public.factory_brand_models where id = requested_model_id) then
    raise exception 'The selected brand model does not exist.';
  end if;

  insert into public.factory_brand_cash_transactions (
    direction, transaction_type, category, description, amount, model_id, created_by
  )
  values (
    entry_direction, requested_entry_type, trim(requested_category),
    trim(requested_description), requested_amount, requested_model_id, auth.uid()
  )
  returning id into transaction_id;
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return transaction_id;
end;
$$;

create or replace function public.admin_receive_factory_brand_inventory(
  requested_inventory_item_id uuid,
  requested_name text,
  requested_category text,
  requested_unit text,
  requested_quantity numeric,
  requested_unit_cost numeric,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  item_id uuid;
  item_record public.factory_brand_inventory_items%rowtype;
  current_balance numeric;
  pending_reservations numeric;
  inventory_transaction_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can receive brand inventory.';
  end if;
  if requested_name is null
     or length(trim(requested_name)) not between 1 and 160
     or requested_category is null
     or requested_category not in ('fabric', 'accessory', 'printing', 'embroidery', 'eyelet', 'other')
     or requested_unit is null
     or length(trim(requested_unit)) not between 1 and 40
     or requested_quantity is null
     or requested_quantity <= 0
     or requested_unit_cost is null
     or requested_unit_cost < 0
     or requested_notes is null
     or length(requested_notes) > 500 then
    raise exception 'Invalid brand inventory receipt.';
  end if;
  if requested_category = 'fabric' then
    raise exception 'Fabric receipts must be recorded with a supplier purchase.';
  end if;

  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance
  from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0)
    into pending_reservations
  from public.factory_brand_sewing_transfers
  where status = 'pending';
  if requested_quantity * requested_unit_cost > current_balance - pending_reservations then
    raise exception 'The inventory purchase exceeds the available brand liquidity after pending sewing transfers.';
  end if;

  if requested_inventory_item_id is not null then
    select * into item_record
    from public.factory_brand_inventory_items
    where id = requested_inventory_item_id
    for update;
    if not found then
      raise exception 'The selected brand inventory item does not exist.';
    end if;
    if item_record.category <> requested_category or item_record.unit <> trim(requested_unit) then
      raise exception 'The inventory category and unit must match the existing item.';
    end if;
    item_id := item_record.id;
  else
    select * into item_record
    from public.factory_brand_inventory_items
    where lower(name) = lower(trim(requested_name))
      and category = requested_category
      and unit = trim(requested_unit)
    order by created_at
    limit 1
    for update;
    if found then
      item_id := item_record.id;
    else
      insert into public.factory_brand_inventory_items (name, category, unit)
      values (trim(requested_name), requested_category, trim(requested_unit))
      returning id into item_id;
      select * into item_record
      from public.factory_brand_inventory_items
      where id = item_id
      for update;
    end if;
  end if;

  update public.factory_brand_inventory_items
  set quantity_available = quantity_available + requested_quantity,
      unit_cost = case
        when quantity_available + requested_quantity = 0 then requested_unit_cost
        else ((quantity_available * unit_cost) + (requested_quantity * requested_unit_cost))
          / (quantity_available + requested_quantity)
      end,
      updated_at = now()
  where id = item_id;

  insert into public.factory_brand_inventory_transactions (
    inventory_item_id, transaction_type, quantity, unit_cost, description, created_by
  )
  values (
    item_id, 'receipt', requested_quantity, requested_unit_cost,
    trim(requested_notes), auth.uid()
  )
  returning id into inventory_transaction_id;

  if round(requested_quantity * requested_unit_cost, 2) > 0 then
    insert into public.factory_brand_cash_transactions (
      direction, transaction_type, category, description, amount, inventory_item_id, reference_id, created_by
    )
    values (
      'expense', 'inventory_purchase', 'مشتريات مخزون البراند',
      concat_ws(' · ', trim(requested_name), nullif(trim(requested_notes), '')),
      round(requested_quantity * requested_unit_cost, 2), item_id, inventory_transaction_id, auth.uid()
    );
  end if;
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return item_id;
end;
$$;

create or replace function public.admin_consume_factory_brand_model_material(
  requested_model_id uuid,
  requested_inventory_item_id uuid,
  requested_category text,
  requested_quantity numeric,
  requested_installation_cost numeric,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  model_record public.factory_brand_models%rowtype;
  item_record public.factory_brand_inventory_items%rowtype;
  material_id uuid;
  inventory_category text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record brand model material consumption.';
  end if;
  if requested_category is null
     or requested_category not in ('accessory', 'eyelet', 'printing', 'embroidery', 'other', 'rib')
     or requested_quantity is null or requested_quantity <= 0
     or requested_installation_cost is null or requested_installation_cost < 0
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand model material consumption.';
  end if;
  if requested_installation_cost > 0 and requested_category <> 'eyelet' then
    raise exception 'Installation costs can only be recorded for eyelets.';
  end if;
  select * into model_record
  from public.factory_brand_models
  where id = requested_model_id
  for update;
  if not found then
    raise exception 'The selected brand model does not exist.';
  end if;
  select * into item_record
  from public.factory_brand_inventory_items
  where id = requested_inventory_item_id
  for update;
  if not found then
    raise exception 'The selected brand inventory item does not exist.';
  end if;
  if item_record.category = 'fabric' then
    if item_record.fabric_type <> 'rib' or requested_category <> 'rib' then
      raise exception 'Base fabric consumption must be recorded with a cutting record.';
    end if;
    inventory_category := 'rib';
  else
    if item_record.category <> requested_category then
      raise exception 'The selected item does not match the requested material category.';
    end if;
    inventory_category := item_record.category;
  end if;
  if item_record.quantity_available < requested_quantity then
    raise exception 'Insufficient stock for brand material: %.', item_record.name;
  end if;

  update public.factory_brand_inventory_items
  set quantity_available = quantity_available - requested_quantity,
      updated_at = now()
  where id = item_record.id;
  insert into public.factory_brand_model_materials (
    model_id, inventory_item_id, item_name, unit, quantity_used, unit_cost,
    inventory_category, installation_cost
  )
  values (
    model_record.id, item_record.id, item_record.name, item_record.unit,
    requested_quantity, item_record.unit_cost, inventory_category, requested_installation_cost
  )
  returning id into material_id;
  insert into public.factory_brand_inventory_transactions (
    inventory_item_id, model_id, transaction_type, quantity, unit_cost, description, created_by
  )
  values (
    item_record.id, model_record.id, 'model_consumption', requested_quantity,
    item_record.unit_cost, coalesce(nullif(trim(requested_notes), ''), model_record.model_name), auth.uid()
  );
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return material_id;
end;
$$;

drop function if exists public.admin_record_factory_brand_model(text, text, integer, numeric, numeric, jsonb);
create or replace function public.admin_record_factory_brand_model(
  requested_model_name text,
  requested_production_quantity integer,
  requested_sewing_wage_per_piece numeric,
  requested_selling_price_per_piece numeric,
  requested_materials jsonb,
  requested_fabric_item_id uuid,
  requested_fabric_quantity_per_piece numeric,
  requested_fabric_waste_percent numeric,
  requested_fabric_total_quantity numeric
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  model_id uuid;
  allocated_serial bigint;
  generated_model_code text;
  fabric_item_record public.factory_brand_inventory_items%rowtype;
  planned_fabric_quantity numeric(14, 3) := 0;
  planned_fabric_unit_cost numeric(14, 4) := 0;
  material_line jsonb;
  item_record public.factory_brand_inventory_items%rowtype;
  item_id uuid;
  used_quantity numeric;
  installation_cost numeric(14, 2);
  inventory_category text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record brand models.';
  end if;
  if requested_model_name is null
     or length(trim(requested_model_name)) not between 1 and 160
     or requested_production_quantity is null
     or requested_production_quantity < 1
     or requested_sewing_wage_per_piece is null
     or requested_sewing_wage_per_piece < 0
     or requested_selling_price_per_piece is null
     or requested_selling_price_per_piece < 0
     or requested_materials is null
     or jsonb_typeof(requested_materials) <> 'array'
     or coalesce(requested_fabric_quantity_per_piece, 0) < 0
     or coalesce(requested_fabric_waste_percent, 4) not between 0 and 100
     or coalesce(requested_fabric_total_quantity, 0) < 0 then
    raise exception 'Invalid brand model costing data.';
  end if;
  if requested_fabric_item_id is null then
    if coalesce(requested_fabric_quantity_per_piece, 0) > 0
       or coalesce(requested_fabric_total_quantity, 0) > 0 then
      raise exception 'Select a fabric stock item before entering fabric consumption.';
    end if;
  else
    select * into fabric_item_record
    from public.factory_brand_inventory_items
    where id = requested_fabric_item_id
    for update;
    if not found or fabric_item_record.category <> 'fabric' or fabric_item_record.fabric_type <> 'fabric' then
      raise exception 'Select a base fabric stock item, not rib.';
    end if;
    if coalesce(requested_fabric_total_quantity, 0) > 0 then
      planned_fabric_quantity := round(requested_fabric_total_quantity, 3);
    else
      planned_fabric_quantity := round(
        requested_production_quantity
        * coalesce(requested_fabric_quantity_per_piece, 0)
        * (1 + coalesce(requested_fabric_waste_percent, 4) / 100),
        3
      );
    end if;
    if planned_fabric_quantity <= 0 then
      raise exception 'Enter fabric quantity per piece or an exact total fabric quantity.';
    end if;
    planned_fabric_unit_cost := fabric_item_record.unit_cost;
  end if;

  perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));
  allocated_serial := nextval('public.factory_model_serial_seq');
  generated_model_code := concat('M-', allocated_serial);
  insert into public.factory_brand_models (
    model_name, model_code, model_serial, production_quantity, sewing_wage_per_piece,
    selling_price_per_piece, fabric_item_id, fabric_quantity_per_piece,
    fabric_waste_percent, fabric_planned_quantity, fabric_unit_cost, created_by
  )
  values (
    trim(requested_model_name), generated_model_code, allocated_serial,
    requested_production_quantity, requested_sewing_wage_per_piece,
    requested_selling_price_per_piece, requested_fabric_item_id,
    coalesce(requested_fabric_quantity_per_piece, 0),
    coalesce(requested_fabric_waste_percent, 4), planned_fabric_quantity,
    planned_fabric_unit_cost, auth.uid()
  )
  returning id into model_id;

  for material_line in select value from jsonb_array_elements(requested_materials)
  loop
    if jsonb_typeof(material_line) <> 'object'
       or coalesce(material_line ->> 'inventoryItemId', '') = ''
       or coalesce(material_line ->> 'quantity', '') !~ '^[0-9]+([.][0-9]{1,3})?$'
       or (material_line ->> 'quantity')::numeric <= 0
       or coalesce(material_line ->> 'installationCost', '0') !~ '^[0-9]+([.][0-9]{1,2})?$' then
      raise exception 'Each brand model material requires an inventory item and a positive quantity.';
    end if;
    item_id := (material_line ->> 'inventoryItemId')::uuid;
    used_quantity := (material_line ->> 'quantity')::numeric;
    installation_cost := coalesce((material_line ->> 'installationCost')::numeric, 0);
    select * into item_record
    from public.factory_brand_inventory_items
    where id = item_id
    for update;
    if not found then
      raise exception 'A selected brand material does not exist.';
    end if;
    if item_record.category = 'fabric' and item_record.fabric_type <> 'rib' then
      raise exception 'Base fabric consumption must be recorded with a brand cutting record.';
    end if;
    if installation_cost > 0 and item_record.category <> 'eyelet' then
      raise exception 'Installation costs can only be recorded for eyelets.';
    end if;
    if item_record.quantity_available < used_quantity then
      raise exception 'Insufficient stock for brand material: %.', item_record.name;
    end if;
    inventory_category := case
      when item_record.category = 'fabric' then 'rib'
      else item_record.category
    end;

    update public.factory_brand_inventory_items
    set quantity_available = quantity_available - used_quantity,
        updated_at = now()
    where id = item_id;
    insert into public.factory_brand_model_materials (
      model_id, inventory_item_id, item_name, unit, quantity_used, unit_cost,
      inventory_category, installation_cost
    )
    values (
      model_id, item_id, item_record.name, item_record.unit, used_quantity, item_record.unit_cost,
      inventory_category, installation_cost
    );
    insert into public.factory_brand_inventory_transactions (
      inventory_item_id, model_id, transaction_type, quantity, unit_cost, description, created_by
    )
    values (
      item_id, model_id, 'model_consumption', used_quantity, item_record.unit_cost,
      trim(requested_model_name), auth.uid()
    );
  end loop;
  return model_id;
end;
$$;

create or replace function public.admin_quick_create_factory_brand_model(
  requested_model_name text,
  requested_components jsonb
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  model_id uuid;
  allocated_serial bigint;
  component_record record;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record brand models.';
  end if;
  if requested_model_name is null
     or length(trim(requested_model_name)) not between 1 and 160
     or requested_components is null
     or jsonb_typeof(requested_components) <> 'array'
     or jsonb_array_length(requested_components) not between 1 and 2
     or exists (
       select 1
       from jsonb_array_elements(requested_components) as component(value)
       where jsonb_typeof(component.value) <> 'string'
          or length(trim(component.value #>> '{}')) not between 1 and 120
     )
     or (
       select count(distinct lower(trim(component.value #>> '{}')))
       from jsonb_array_elements(requested_components) as component(value)
     ) <> jsonb_array_length(requested_components) then
    raise exception 'Enter a model name and one or two distinct component names.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));
  allocated_serial := nextval('public.factory_model_serial_seq');
  insert into public.factory_brand_models (model_name, model_code, model_serial, created_by)
  values (trim(requested_model_name), concat('M-', allocated_serial), allocated_serial, auth.uid())
  returning id into model_id;

  for component_record in
    select component_name, component_order
    from jsonb_array_elements_text(requested_components) with ordinality
      as component(component_name, component_order)
  loop
    insert into public.factory_brand_model_components (
      model_id, component_order, component_name, created_by
    )
    values (
      model_id, component_record.component_order, trim(component_record.component_name), auth.uid()
    );
  end loop;
  return model_id;
end;
$$;

create or replace function public.admin_add_factory_brand_model_component(
  requested_model_id uuid,
  requested_component_name text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  model_component_count integer;
  component_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can add brand model components.';
  end if;
  if requested_component_name is null
     or length(trim(requested_component_name)) not between 1 and 120 then
    raise exception 'Enter a valid brand model component name.';
  end if;
  perform 1 from public.factory_brand_models where id = requested_model_id for update;
  if not found then
    raise exception 'The selected brand model does not exist.';
  end if;
  select count(*) into model_component_count
  from public.factory_brand_model_components
  where model_id = requested_model_id;
  if model_component_count >= 2 then
    raise exception 'A brand model can have at most two tracked components.';
  end if;
  if exists (
    select 1 from public.factory_brand_model_components
    where model_id = requested_model_id
      and lower(trim(component_name)) = lower(trim(requested_component_name))
  ) then
    raise exception 'This component name already exists for the selected model.';
  end if;
  insert into public.factory_brand_model_components (
    model_id, component_order, component_name, created_by
  )
  values (
    requested_model_id, model_component_count + 1, trim(requested_component_name), auth.uid()
  )
  returning id into component_id;
  return component_id;
end;
$$;

create or replace function public.admin_update_factory_brand_model_pricing(
  requested_model_id uuid,
  requested_selling_price_per_piece numeric,
  requested_sewing_wage_per_piece numeric
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update brand model pricing.';
  end if;
  if requested_selling_price_per_piece is null or requested_selling_price_per_piece < 0
     or requested_sewing_wage_per_piece is null or requested_sewing_wage_per_piece < 0 then
    raise exception 'Selling price and sewing wage must be zero or greater.';
  end if;
  update public.factory_brand_models
  set selling_price_per_piece = requested_selling_price_per_piece,
      sewing_wage_per_piece = requested_sewing_wage_per_piece
  where id = requested_model_id;
  if not found then
    raise exception 'The selected brand model does not exist.';
  end if;
end;
$$;

create or replace function public.admin_create_factory_brand_sewing_transfer(
  requested_amount numeric,
  requested_description text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  transfer_id uuid;
  current_balance numeric;
  pending_reservations numeric;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can request brand sewing transfers.';
  end if;
  if requested_amount is null
     or requested_amount <= 0
     or requested_description is null
     or length(requested_description) > 500 then
    raise exception 'Enter a positive sewing transfer amount and valid description.';
  end if;

  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance
  from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0)
    into pending_reservations
  from public.factory_brand_sewing_transfers
  where status = 'pending';
  if requested_amount > current_balance - pending_reservations then
    raise exception 'The transfer exceeds available brand liquidity after other pending sewing transfers.';
  end if;

  insert into public.factory_brand_sewing_transfers (amount, description, requested_by)
  values (requested_amount, trim(requested_description), auth.uid())
  returning id into transfer_id;
  insert into public.factory_notifications (
    actor_user_id, event_type, message, target_hash, source_table, source_id
  )
  values (
    auth.uid(), 'brand_sewing_transfer_pending',
    format('دفعة تشغيل - براند المتميز بانتظار التأكيد: %s ج.م%s',
      requested_amount::text,
      case when nullif(trim(requested_description), '') is null then ''
        else format(' · %s', trim(requested_description)) end),
    '#finance', 'factory_brand_sewing_transfers', transfer_id::text
  );
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return transfer_id;
end;
$$;

create or replace function public.admin_confirm_factory_brand_sewing_transfer(
  requested_transfer_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  transfer_record public.factory_brand_sewing_transfers%rowtype;
  current_balance numeric;
  other_pending_reservations numeric;
  treasury_transaction_id uuid;
  brand_transaction_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can confirm brand sewing transfers.';
  end if;
  if requested_transfer_id is null then
    raise exception 'A valid pending sewing transfer is required.';
  end if;

  select * into transfer_record
  from public.factory_brand_sewing_transfers
  where id = requested_transfer_id
  for update;
  if not found or transfer_record.status <> 'pending' then
    raise exception 'This sewing transfer is no longer pending.';
  end if;

  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance
  from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0)
    into other_pending_reservations
  from public.factory_brand_sewing_transfers
  where status = 'pending'
    and id <> requested_transfer_id;
  if transfer_record.amount > current_balance - other_pending_reservations then
    raise exception 'The brand no longer has sufficient available liquidity for this transfer.';
  end if;

  insert into public.factory_cash_transactions (
    direction, category, description, amount, payment_method, occurred_at, created_by
  )
  values (
    'income', 'دفعة تشغيل - براند المتميز',
    concat_ws(' · ', 'دفعة تشغيل - براند المتميز', nullif(trim(transfer_record.description), '')),
    transfer_record.amount, 'تحويل داخلي', now(), auth.uid()
  )
  returning id into treasury_transaction_id;

  insert into public.factory_brand_cash_transactions (
    direction, transaction_type, category, description, amount, reference_id, created_by
  )
  values (
    'expense', 'sewing_transfer', 'دفعة تشغيل للخياطة',
    coalesce(nullif(trim(transfer_record.description), ''), 'تحويل تشغيل إلى الخياطة'),
    transfer_record.amount, requested_transfer_id, auth.uid()
  )
  returning id into brand_transaction_id;

  update public.factory_brand_sewing_transfers
  set status = 'confirmed',
      confirmed_by = auth.uid(),
      confirmed_at = now(),
      factory_cash_transaction_id = treasury_transaction_id
  where id = requested_transfer_id;
  update public.factory_brand_accounts set updated_at = now() where id = 1;
end;
$$;

drop function if exists public.admin_record_factory_brand_cutting(uuid, uuid, integer, jsonb, numeric, text, text);
create or replace function public.admin_record_factory_brand_cutting(
  requested_model_id uuid,
  requested_fabric_item_id uuid,
  requested_quantity integer,
  requested_size_breakdown jsonb,
  requested_fabric_quantity numeric,
  requested_cutter_name text,
  requested_notes text,
  requested_component_id uuid,
  requested_production_quantity integer
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  model_record public.factory_brand_models%rowtype;
  fabric_record public.factory_brand_inventory_items%rowtype;
  component_record public.factory_brand_model_components%rowtype;
  cutting_record_id uuid;
  inventory_transaction_id uuid;
  size_total numeric;
  component_quantity numeric;
  largest_component_quantity numeric;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record brand cutting.';
  end if;
  if requested_quantity is null or requested_quantity < 1
     or requested_production_quantity is null or requested_production_quantity < requested_quantity
     or requested_production_quantity > 1000000
     or requested_fabric_quantity is null or requested_fabric_quantity <= 0
     or requested_size_breakdown is null
     or jsonb_typeof(requested_size_breakdown) <> 'object'
     or requested_cutter_name is null
     or length(trim(requested_cutter_name)) not between 1 and 120
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand cutting data.';
  end if;
  if exists (
    select 1
    from jsonb_each_text(requested_size_breakdown) as size_entry(size_name, quantity_text)
    where length(trim(size_name)) = 0
       or quantity_text !~ '^[1-9][0-9]*$'
  ) or jsonb_object_length(requested_size_breakdown) = 0 then
    raise exception 'Each brand cutting size needs a positive whole-number quantity.';
  end if;
  select coalesce(sum(quantity_text::numeric), 0)
    into size_total
  from jsonb_each_text(requested_size_breakdown) as size_entry(size_name, quantity_text);
  if size_total <> requested_quantity then
    raise exception 'The size quantities must add up to the cutting quantity.';
  end if;

  select * into model_record
  from public.factory_brand_models
  where id = requested_model_id
  for update;
  if not found then
    raise exception 'The selected brand model does not exist.';
  end if;
  select * into component_record
  from public.factory_brand_model_components
  where id = requested_component_id and model_id = model_record.id;
  if not found then
    raise exception 'Select a component that belongs to the selected brand model.';
  end if;
  select coalesce(sum(quantity), 0) into component_quantity
  from public.factory_brand_cutting_records
  where model_id = model_record.id and component_id = component_record.id;
  if component_quantity + requested_quantity > requested_production_quantity then
    raise exception 'The cut quantity would exceed this component''s shared model target.';
  end if;
  select coalesce(max(component_total), 0) into largest_component_quantity
  from (
    select sum(quantity) as component_total
    from public.factory_brand_cutting_records
    where model_id = model_record.id
    group by component_id
  ) component_totals;
  if largest_component_quantity > requested_production_quantity then
    raise exception 'The shared model target cannot be lower than an already-cut component quantity.';
  end if;
  select * into fabric_record
  from public.factory_brand_inventory_items
  where id = requested_fabric_item_id
  for update;
  if not found or fabric_record.category <> 'fabric' then
    raise exception 'Select an available brand fabric item.';
  end if;
  if fabric_record.quantity_available < requested_fabric_quantity then
    raise exception 'Insufficient brand fabric stock.';
  end if;

  update public.factory_brand_inventory_items
  set quantity_available = quantity_available - requested_fabric_quantity,
      updated_at = now()
  where id = fabric_record.id;
  insert into public.factory_brand_inventory_transactions (
    inventory_item_id, model_id, transaction_type, quantity, unit_cost, description, created_by
  )
  values (
    fabric_record.id, model_record.id, 'model_consumption', requested_fabric_quantity,
    fabric_record.unit_cost, format('قص %s · %s قطعة', trim(requested_cutter_name), requested_quantity), auth.uid()
  )
  returning id into inventory_transaction_id;
  insert into public.factory_brand_cutting_records (
    model_id, component_id, fabric_item_id, quantity, size_breakdown, fabric_quantity, fabric_unit_cost,
    cutter_name, notes, created_by
  )
  values (
    model_record.id, component_record.id, fabric_record.id, requested_quantity, requested_size_breakdown,
    requested_fabric_quantity, fabric_record.unit_cost, trim(requested_cutter_name),
    trim(requested_notes), auth.uid()
  )
  returning id into cutting_record_id;
  update public.factory_brand_models
  set production_quantity = requested_production_quantity,
      production_status = case when production_status in ('planned', 'cutting') then 'cutting' else production_status end,
      status_notes = case when nullif(trim(requested_notes), '') is null then status_notes else trim(requested_notes) end
  where id = model_record.id;
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return cutting_record_id;
end;
$$;

create or replace function public.admin_update_factory_brand_model_status(
  requested_model_id uuid,
  requested_status text,
  requested_assignee text,
  requested_notes text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update brand model status.';
  end if;
  if requested_status is null
     or requested_status not in ('planned', 'cutting', 'dyeing', 'printing', 'sewing', 'embroidery', 'eyelet', 'ready', 'finished')
     or requested_assignee is null or length(requested_assignee) > 160
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand model status.';
  end if;
  update public.factory_brand_models
  set production_status = requested_status,
      current_assignee = trim(requested_assignee),
      status_notes = trim(requested_notes)
  where id = requested_model_id;
  if not found then
    raise exception 'The selected brand model does not exist.';
  end if;
end;
$$;

create or replace function public.admin_record_factory_brand_work_assignment(
  requested_model_id uuid,
  requested_process_type text,
  requested_contractor_name text,
  requested_quantity integer,
  requested_total_amount numeric,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  model_record public.factory_brand_models%rowtype;
  assignment_id uuid;
  next_status text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can assign brand work.';
  end if;
  if requested_process_type is null
     or requested_process_type not in ('printing', 'sewing', 'embroidery', 'eyelet')
     or requested_contractor_name is null
     or length(trim(requested_contractor_name)) not between 1 and 160
     or requested_quantity is null or requested_quantity < 1
     or requested_total_amount is null or requested_total_amount <= 0
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand work assignment.';
  end if;
  select * into model_record
  from public.factory_brand_models
  where id = requested_model_id
  for update;
  if not found then
    raise exception 'The selected brand model does not exist.';
  end if;

  insert into public.factory_brand_work_assignments (
    model_id, process_type, contractor_name, quantity, total_amount, notes, created_by
  )
  values (
    model_record.id, requested_process_type, trim(requested_contractor_name),
    requested_quantity, requested_total_amount, trim(requested_notes), auth.uid()
  )
  returning id into assignment_id;
  next_status := requested_process_type;
  update public.factory_brand_models
  set production_status = next_status,
      current_assignee = trim(requested_contractor_name),
      status_notes = trim(requested_notes)
  where id = model_record.id;
  return assignment_id;
end;
$$;

create or replace function public.admin_update_factory_brand_work_assignment_status(
  requested_assignment_id uuid,
  requested_status text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update brand work assignments.';
  end if;
  if requested_status is null or requested_status not in ('assigned', 'in_progress', 'completed') then
    raise exception 'Invalid brand work assignment status.';
  end if;
  update public.factory_brand_work_assignments
  set status = requested_status, updated_at = now()
  where id = requested_assignment_id;
  if not found then
    raise exception 'The selected contractor assignment does not exist.';
  end if;
end;
$$;

create or replace function public.admin_pay_factory_brand_work_assignment(
  requested_assignment_id uuid,
  requested_amount numeric,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  assignment_record public.factory_brand_work_assignments%rowtype;
  payment_id uuid;
  paid_so_far numeric;
  current_balance numeric;
  pending_reservations numeric;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can pay brand contractors.';
  end if;
  if requested_amount is null or requested_amount <= 0
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand contractor payment.';
  end if;
  select * into assignment_record
  from public.factory_brand_work_assignments
  where id = requested_assignment_id
  for update;
  if not found then
    raise exception 'The selected contractor assignment does not exist.';
  end if;
  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(amount), 0) into paid_so_far
  from public.factory_brand_work_payments
  where assignment_id = assignment_record.id;
  if requested_amount > assignment_record.total_amount - paid_so_far then
    raise exception 'The payment exceeds the contractor balance.';
  end if;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance
  from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0) into pending_reservations
  from public.factory_brand_sewing_transfers where status = 'pending';
  if requested_amount > current_balance - pending_reservations then
    raise exception 'The payment exceeds available brand liquidity.';
  end if;

  insert into public.factory_brand_work_payments (assignment_id, amount, notes, created_by)
  values (assignment_record.id, requested_amount, trim(requested_notes), auth.uid())
  returning id into payment_id;
  insert into public.factory_brand_cash_transactions (
    direction, transaction_type, category, description, amount, model_id, reference_id, created_by
  )
  values (
    'expense', 'operating_expense',
    case assignment_record.process_type
      when 'printing' then 'سداد طباعة'
      when 'embroidery' then 'سداد تطريز'
      when 'eyelet' then 'سداد عراوي'
      else 'سداد خياطة'
    end,
    concat_ws(' · ', assignment_record.contractor_name, nullif(trim(requested_notes), '')),
    requested_amount, assignment_record.model_id, payment_id, auth.uid()
  );
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return payment_id;
end;
$$;

create or replace function public.admin_create_factory_brand_fabric_supplier(
  requested_name text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  supplier_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can manage brand fabric suppliers.';
  end if;
  if requested_name is null or length(trim(requested_name)) not between 1 and 160 then
    raise exception 'Enter a valid brand fabric supplier name.';
  end if;
  select id into supplier_id
  from public.factory_brand_fabric_suppliers
  where lower(trim(name)) = lower(trim(requested_name))
  for update;
  if supplier_id is null then
    begin
      insert into public.factory_brand_fabric_suppliers (name, created_by)
      values (trim(requested_name), auth.uid())
      returning id into supplier_id;
    exception when unique_violation then
      select id into supplier_id
      from public.factory_brand_fabric_suppliers
      where lower(trim(name)) = lower(trim(requested_name))
      for update;
    end;
  end if;
  return supplier_id;
end;
$$;

drop function if exists public.admin_record_factory_brand_fabric_purchase(uuid, text, text, text, text, text, numeric, numeric, numeric, numeric, text, date, text);
create or replace function public.admin_record_factory_brand_fabric_purchase(
  requested_inventory_item_id uuid,
  requested_fabric_name text,
  requested_fabric_type text,
  requested_color text,
  requested_supplier_name text,
  requested_unit text,
  requested_quantity numeric,
  requested_package_count numeric,
  requested_unit_price numeric,
  requested_paid_amount numeric,
  requested_payment_terms text,
  requested_first_payment_date date,
  requested_payment_due_date date,
  requested_payment_due_in_days integer,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  item_record public.factory_brand_inventory_items%rowtype;
  item_id uuid;
  supplier_id uuid;
  purchase_id uuid;
  inventory_transaction_id uuid;
  payment_id uuid;
  purchase_total numeric(14, 2);
  recorded_package_count numeric(14, 3);
  calculated_due_date date;
  current_balance numeric;
  pending_reservations numeric;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record brand fabric purchases.';
  end if;
  if requested_fabric_name is null or length(trim(requested_fabric_name)) not between 1 and 160
     or requested_fabric_type is null or requested_fabric_type not in ('fabric', 'rib')
     or requested_color is null or length(trim(requested_color)) > 80
     or requested_supplier_name is null or length(trim(requested_supplier_name)) not between 1 and 160
     or requested_unit is null or length(trim(requested_unit)) not between 1 and 40
     or requested_quantity is null or requested_quantity <= 0
     or coalesce(requested_package_count, 0) < 0
     or requested_unit_price is null or requested_unit_price <= 0
     or requested_paid_amount is null or requested_paid_amount < 0
     or requested_payment_terms is null or requested_payment_terms not in ('cash', 'credit')
     or requested_first_payment_date is null
     or (requested_payment_due_date is not null and requested_payment_due_in_days is not null)
     or (requested_payment_due_in_days is not null and requested_payment_due_in_days not between 1 and 3650)
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand fabric purchase.';
  end if;
  purchase_total := round(requested_quantity * requested_unit_price, 2);
  if purchase_total <= 0 or requested_paid_amount > purchase_total then
    raise exception 'The paid amount must be between zero and the total purchase price.';
  end if;
  if requested_payment_terms = 'cash' and requested_paid_amount <> purchase_total then
    raise exception 'Cash fabric purchases must be fully paid at the time of purchase.';
  end if;
  if requested_payment_terms = 'credit'
     and requested_payment_due_date is null
     and requested_payment_due_in_days is null then
    raise exception 'A next payment date or due interval is required for credit fabric purchases.';
  end if;
  if requested_payment_due_date is not null
     and requested_payment_due_date <= requested_first_payment_date then
    raise exception 'The next fabric payment date must be after the first payment date.';
  end if;
  if requested_payment_terms = 'cash'
     and (requested_payment_due_date is not null or requested_payment_due_in_days is not null) then
    raise exception 'Cash fabric purchases cannot have a future payment date.';
  end if;
  calculated_due_date := coalesce(
    requested_payment_due_date,
    case when requested_payment_due_in_days is not null
      then requested_first_payment_date + requested_payment_due_in_days
      else null
    end
  );
  recorded_package_count := case
    when trim(requested_unit) = 'طوب' then round(requested_quantity, 3)
    else round(coalesce(requested_package_count, 0), 3)
  end;
  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0) into pending_reservations
  from public.factory_brand_sewing_transfers where status = 'pending';
  if requested_paid_amount > current_balance - pending_reservations then
    raise exception 'The payment exceeds available brand liquidity.';
  end if;

  select id into supplier_id
  from public.factory_brand_fabric_suppliers
  where lower(trim(name)) = lower(trim(requested_supplier_name))
  for update;
  if supplier_id is null then
    begin
      insert into public.factory_brand_fabric_suppliers (name, created_by)
      values (trim(requested_supplier_name), auth.uid())
      returning id into supplier_id;
    exception when unique_violation then
      select id into supplier_id
      from public.factory_brand_fabric_suppliers
      where lower(trim(name)) = lower(trim(requested_supplier_name))
      for update;
    end;
  end if;

  if requested_inventory_item_id is not null then
    select * into item_record from public.factory_brand_inventory_items
    where id = requested_inventory_item_id for update;
    if not found or item_record.category <> 'fabric'
       or item_record.fabric_type <> requested_fabric_type
       or lower(trim(item_record.name)) <> lower(trim(requested_fabric_name))
       or item_record.color <> trim(requested_color)
       or item_record.unit <> trim(requested_unit) then
      raise exception 'Select the matching brand fabric type, color, and unit.';
    end if;
    item_id := item_record.id;
  else
    select * into item_record from public.factory_brand_inventory_items
    where lower(name) = lower(trim(requested_fabric_name))
      and category = 'fabric'
      and fabric_type = requested_fabric_type
      and color = trim(requested_color)
      and unit = trim(requested_unit)
    order by created_at limit 1 for update;
    if found then
      item_id := item_record.id;
    else
      insert into public.factory_brand_inventory_items (
        name, category, unit, fabric_type, color
      )
      values (
        trim(requested_fabric_name), 'fabric', trim(requested_unit),
        requested_fabric_type, trim(requested_color)
      )
      returning id into item_id;
      select * into item_record from public.factory_brand_inventory_items
      where id = item_id for update;
    end if;
  end if;

  update public.factory_brand_inventory_items
  set quantity_available = quantity_available + requested_quantity,
      package_count = package_count + recorded_package_count,
      unit_cost = ((quantity_available * unit_cost) + (requested_quantity * requested_unit_price))
        / (quantity_available + requested_quantity),
      updated_at = now()
  where id = item_id;
  insert into public.factory_brand_inventory_transactions (
    inventory_item_id, transaction_type, quantity, unit_cost, description, created_by
  )
  values (
    item_id, 'receipt', requested_quantity, requested_unit_price,
    concat_ws(' · ', trim(requested_supplier_name), trim(requested_notes)), auth.uid()
  )
  returning id into inventory_transaction_id;
  insert into public.factory_brand_fabric_purchases (
    inventory_item_id, supplier_id, supplier_name, fabric_name, fabric_type, color,
    unit, quantity, package_count, unit_price, total_amount, payment_terms,
    first_payment_date, payment_due_date, payment_due_in_days, notes,
    inventory_transaction_id, created_by
  )
  values (
    item_id, supplier_id, trim(requested_supplier_name), trim(requested_fabric_name),
    requested_fabric_type, trim(requested_color), trim(requested_unit), requested_quantity,
    recorded_package_count, requested_unit_price, purchase_total, requested_payment_terms,
    requested_first_payment_date, calculated_due_date, requested_payment_due_in_days,
    trim(requested_notes), inventory_transaction_id, auth.uid()
  )
  returning id into purchase_id;
  if requested_paid_amount > 0 then
    insert into public.factory_brand_fabric_supplier_payments (
      purchase_id, amount, paid_on, payment_method, notes, created_by
    )
    values (    purchase_id, requested_paid_amount, requested_first_payment_date,
    case when requested_payment_terms = 'cash' then 'نقدي' else 'دفعة مقدمة' end,
    trim(requested_notes), auth.uid())
    returning id into payment_id;
    insert into public.factory_brand_cash_transactions (
      direction, transaction_type, category, description, amount, inventory_item_id, reference_id, created_by
    )
    values (
      'expense', 'inventory_purchase', 'دفعة شراء قماش',
      concat_ws(' · ', trim(requested_fabric_name), trim(requested_supplier_name)),
      requested_paid_amount, item_id, payment_id, auth.uid()
    );
  end if;
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return purchase_id;
end;
$$;

drop function if exists public.admin_record_factory_brand_fabric_purchase(
  uuid, text, text, text, text, text, numeric, numeric, numeric, numeric, text, date, date, integer, text
);
create or replace function public.admin_record_factory_brand_fabric_invoice(
  requested_source_type text,
  requested_supplier_name text,
  requested_lines jsonb,
  requested_paid_amount numeric,
  requested_payment_terms text,
  requested_first_payment_date date,
  requested_payment_due_date date,
  requested_payment_due_in_days integer,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  item_record public.factory_brand_inventory_items%rowtype;
  supplier_id uuid;
  purchase_id uuid;
  item_id uuid;
  line_inventory_transaction_id uuid;
  first_item_id uuid;
  payment_id uuid;
  line_json jsonb;
  first_line jsonb;
  line_index integer := 0;
  line_quantity numeric(14, 3);
  line_package_count numeric(14, 3);
  line_unit_price numeric(14, 4);
  line_total numeric(14, 2);
  purchase_total numeric(14, 2) := 0;
  calculated_due_date date;
  current_balance numeric;
  pending_reservations numeric;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record brand fabric invoices.';
  end if;
  if requested_source_type is null
     or requested_source_type not in ('supplier', 'cash_shop')
     or requested_lines is null
     or jsonb_typeof(requested_lines) <> 'array'
     or jsonb_array_length(requested_lines) not between 1 and 100
     or requested_paid_amount is null or requested_paid_amount < 0
     or requested_payment_terms is null or requested_payment_terms not in ('cash', 'credit')
     or requested_first_payment_date is null
     or (requested_payment_due_date is not null and requested_payment_due_in_days is not null)
     or (requested_payment_due_in_days is not null and requested_payment_due_in_days not between 1 and 3650)
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand fabric invoice.';
  end if;
  if requested_source_type = 'supplier'
     and (requested_supplier_name is null or length(trim(requested_supplier_name)) not between 1 and 160) then
    raise exception 'Select a registered fabric supplier.';
  end if;
  if requested_source_type = 'cash_shop'
     and (requested_payment_terms <> 'cash'
       or (requested_supplier_name is not null and length(trim(requested_supplier_name)) > 160)) then
    raise exception 'Cash-shop invoices require cash terms and an optional shop name.';
  end if;
  if requested_payment_terms = 'credit'
     and requested_source_type <> 'supplier' then
    raise exception 'Credit invoices must be assigned to a registered supplier.';
  end if;

  for line_json in select value from jsonb_array_elements(requested_lines)
  loop
    if jsonb_typeof(line_json) <> 'object'
       or coalesce(length(trim(line_json ->> 'fabricName')), 0) not between 1 and 160
       or coalesce(line_json ->> 'fabricType', '') not in ('fabric', 'rib')
       or length(trim(coalesce(line_json ->> 'color', ''))) > 80
       or coalesce(length(trim(line_json ->> 'unit')), 0) not between 1 and 40
       or coalesce(line_json ->> 'quantity', '') !~ '^[0-9]+([.][0-9]{1,3})?$'
       or (line_json ->> 'quantity')::numeric <= 0
       or coalesce(line_json ->> 'packageCount', '0') !~ '^[0-9]+([.][0-9]{1,3})?$'
       or coalesce(line_json ->> 'packageCount', '0')::numeric < 0
       or coalesce(line_json ->> 'unitPrice', '') !~ '^[0-9]+([.][0-9]{1,4})?$'
       or (line_json ->> 'unitPrice')::numeric <= 0
       or ((line_json ->> 'inventoryItemId') is not null
         and (line_json ->> 'inventoryItemId') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') then
      raise exception 'Each invoice line needs a valid fabric or rib item, unit, quantity, and unit price.';
    end if;
    line_total := round(
      (line_json ->> 'quantity')::numeric * (line_json ->> 'unitPrice')::numeric, 2
    );
    if line_total <= 0 then
      raise exception 'Every invoice line must have a positive total.';
    end if;
    purchase_total := purchase_total + line_total;
  end loop;
  if requested_paid_amount > purchase_total then
    raise exception 'The paid amount must not exceed the invoice total.';
  end if;
  if requested_payment_terms = 'cash' and requested_paid_amount <> purchase_total then
    raise exception 'Cash fabric invoices must be fully paid at the time of purchase.';
  end if;
  if requested_payment_terms = 'credit'
     and requested_payment_due_date is null
     and requested_payment_due_in_days is null then
    raise exception 'A next payment date or due interval is required for credit invoices.';
  end if;
  if requested_payment_due_date is not null
     and requested_payment_due_date <= requested_first_payment_date then
    raise exception 'The next fabric payment date must be after the first payment date.';
  end if;
  if requested_payment_terms = 'cash'
     and (requested_payment_due_date is not null or requested_payment_due_in_days is not null) then
    raise exception 'Cash fabric invoices cannot have a future payment date.';
  end if;
  calculated_due_date := coalesce(
    requested_payment_due_date,
    case when requested_payment_due_in_days is not null
      then requested_first_payment_date + requested_payment_due_in_days
      else null
    end
  );
  first_line := requested_lines -> 0;
  if requested_source_type = 'supplier' then
    select id into supplier_id
    from public.factory_brand_fabric_suppliers
    where lower(trim(name)) = lower(trim(requested_supplier_name))
    for update;
    if supplier_id is null then
      raise exception 'The selected supplier is not registered. Add the supplier before recording this invoice.';
    end if;
  end if;

  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance
  from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0) into pending_reservations
  from public.factory_brand_sewing_transfers where status = 'pending';
  if requested_paid_amount > current_balance - pending_reservations then
    raise exception 'The payment exceeds available brand liquidity.';
  end if;

  insert into public.factory_brand_fabric_purchases (
    inventory_item_id, supplier_id, supplier_name, purchase_source,
    fabric_name, fabric_type, color, unit, quantity, package_count, unit_price,
    total_amount, payment_terms, first_payment_date, payment_due_date,
    payment_due_in_days, notes, created_by
  )
  values (
    null, supplier_id, nullif(trim(requested_supplier_name), ''), requested_source_type,
    trim(first_line ->> 'fabricName'), first_line ->> 'fabricType',
    trim(coalesce(first_line ->> 'color', '')), trim(first_line ->> 'unit'),
    (first_line ->> 'quantity')::numeric,
    case when trim(first_line ->> 'unit') = 'طوب'
      then (first_line ->> 'quantity')::numeric
      else coalesce((first_line ->> 'packageCount')::numeric, 0)
    end,
    (first_line ->> 'unitPrice')::numeric, purchase_total, requested_payment_terms,
    requested_first_payment_date, calculated_due_date, requested_payment_due_in_days,
    trim(requested_notes), auth.uid()
  )
  returning id into purchase_id;

  for line_json in select value from jsonb_array_elements(requested_lines)
  loop
    line_index := line_index + 1;
    line_quantity := (line_json ->> 'quantity')::numeric;
    line_unit_price := (line_json ->> 'unitPrice')::numeric;
    line_package_count := case
      when trim(line_json ->> 'unit') = 'طوب' then line_quantity
      else coalesce((line_json ->> 'packageCount')::numeric, 0)
    end;
    line_total := round(line_quantity * line_unit_price, 2);

    if line_json ->> 'inventoryItemId' is not null then
      select * into item_record
      from public.factory_brand_inventory_items
      where id = (line_json ->> 'inventoryItemId')::uuid
      for update;
      if not found or item_record.category <> 'fabric'
         or item_record.fabric_type <> (line_json ->> 'fabricType')
         or lower(trim(item_record.name)) <> lower(trim(line_json ->> 'fabricName'))
         or item_record.color <> trim(coalesce(line_json ->> 'color', ''))
         or item_record.unit <> trim(line_json ->> 'unit') then
        raise exception 'Select the matching fabric type, color, and unit for invoice line %.', line_index;
      end if;
      item_id := item_record.id;
    else
      select * into item_record
      from public.factory_brand_inventory_items
      where lower(trim(name)) = lower(trim(line_json ->> 'fabricName'))
        and category = 'fabric'
        and fabric_type = (line_json ->> 'fabricType')
        and color = trim(coalesce(line_json ->> 'color', ''))
        and unit = trim(line_json ->> 'unit')
      order by created_at
      limit 1
      for update;
      if found then
        item_id := item_record.id;
      else
        insert into public.factory_brand_inventory_items (
          name, category, unit, fabric_type, color
        )
        values (
          trim(line_json ->> 'fabricName'), 'fabric', trim(line_json ->> 'unit'),
          line_json ->> 'fabricType', trim(coalesce(line_json ->> 'color', ''))
        )
        returning id into item_id;
        select * into item_record
        from public.factory_brand_inventory_items
        where id = item_id
        for update;
      end if;
    end if;

    update public.factory_brand_inventory_items
    set quantity_available = quantity_available + line_quantity,
        package_count = package_count + line_package_count,
        unit_cost = ((quantity_available * unit_cost) + (line_quantity * line_unit_price))
          / (quantity_available + line_quantity),
        updated_at = now()
    where id = item_id;
    insert into public.factory_brand_inventory_transactions (
      inventory_item_id, transaction_type, quantity, unit_cost, description, created_by
    )
    values (
      item_id, 'receipt', line_quantity, line_unit_price,
      concat_ws(' · ', coalesce(nullif(trim(requested_supplier_name), ''), 'شراء نقدي من محل'), trim(requested_notes)),
      auth.uid()
    )
    returning id into line_inventory_transaction_id;
    insert into public.factory_brand_fabric_purchase_items (
      purchase_id, line_number, inventory_item_id, fabric_name, fabric_type, color, unit,
      quantity, package_count, unit_price, total_amount, inventory_transaction_id
    )
    values (
      purchase_id, line_index, item_id, trim(line_json ->> 'fabricName'),
      line_json ->> 'fabricType', trim(coalesce(line_json ->> 'color', '')),
      trim(line_json ->> 'unit'), line_quantity, line_package_count, line_unit_price,
      line_total, line_inventory_transaction_id
    );
    if line_index = 1 then
      first_item_id := item_id;
      update public.factory_brand_fabric_purchases
      set inventory_item_id = first_item_id,
          inventory_transaction_id = line_inventory_transaction_id
      where id = purchase_id;
    end if;
  end loop;

  if requested_paid_amount > 0 then
    insert into public.factory_brand_fabric_supplier_payments (
      purchase_id, amount, paid_on, payment_method, notes, created_by
    )
    values (
      purchase_id, requested_paid_amount, requested_first_payment_date,
      case when requested_payment_terms = 'cash' then 'نقدي' else 'دفعة مقدمة' end,
      trim(requested_notes), auth.uid()
    )
    returning id into payment_id;
    insert into public.factory_brand_cash_transactions (
      direction, transaction_type, category, description, amount,
      inventory_item_id, reference_id, created_by
    )
    values (
      'expense', 'inventory_purchase', 'دفعة شراء قماش وريب',
      concat_ws(' · ', coalesce(nullif(trim(requested_supplier_name), ''), 'شراء نقدي من محل'), trim(requested_notes)),
      requested_paid_amount, first_item_id, payment_id, auth.uid()
    );
  end if;
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return purchase_id;
end;
$$;

drop function if exists public.admin_pay_factory_brand_fabric_supplier(uuid, numeric, text, text);
create or replace function public.admin_pay_factory_brand_fabric_supplier(
  requested_purchase_id uuid,
  requested_amount numeric,
  requested_payment_method text,
  requested_notes text,
  requested_paid_on date
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  purchase_record public.factory_brand_fabric_purchases%rowtype;
  payment_id uuid;
  paid_so_far numeric;
  current_balance numeric;
  pending_reservations numeric;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can pay brand fabric suppliers.';
  end if;
  if requested_amount is null or requested_amount <= 0
     or requested_payment_method is null or length(trim(requested_payment_method)) not between 1 and 80
     or requested_paid_on is null
     or requested_notes is null or length(requested_notes) > 500 then
    raise exception 'Invalid brand fabric supplier payment.';
  end if;
  select * into purchase_record from public.factory_brand_fabric_purchases
  where id = requested_purchase_id for update;
  if not found then
    raise exception 'The selected fabric purchase does not exist.';
  end if;
  perform 1 from public.factory_brand_accounts where id = 1 for update;
  select coalesce(sum(amount), 0) into paid_so_far
  from public.factory_brand_fabric_supplier_payments
  where purchase_id = purchase_record.id;
  if requested_amount > purchase_record.total_amount - paid_so_far then
    raise exception 'The payment exceeds the fabric supplier balance.';
  end if;
  select coalesce(sum(case when direction = 'income' then amount else -amount end), 0)
    into current_balance from public.factory_brand_cash_transactions;
  select coalesce(sum(amount), 0) into pending_reservations
  from public.factory_brand_sewing_transfers where status = 'pending';
  if requested_amount > current_balance - pending_reservations then
    raise exception 'The payment exceeds available brand liquidity.';
  end if;

  insert into public.factory_brand_fabric_supplier_payments (
    purchase_id, amount, paid_on, payment_method, notes, created_by
  )
  values (
    purchase_record.id, requested_amount, requested_paid_on,
    trim(requested_payment_method), trim(requested_notes), auth.uid()
  )
  returning id into payment_id;
  insert into public.factory_brand_cash_transactions (
    direction, transaction_type, category, description, amount, inventory_item_id, reference_id, created_by
  )
  values (
    'expense', 'inventory_purchase', 'سداد مورد القماش',
    concat_ws(' · ', purchase_record.supplier_name, purchase_record.fabric_name, nullif(trim(requested_notes), '')),
    requested_amount, purchase_record.inventory_item_id, payment_id, auth.uid()
  );
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  return payment_id;
end;
$$;

create table if not exists public.factory_account_expenses (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references public.factory_clients (id) on delete cascade,
  category text not null check (length(trim(category)) between 1 and 120),
  description text not null check (length(trim(description)) between 1 and 500),
  amount numeric(14, 2) not null check (amount > 0),
  charge_to_customer boolean not null default true,
  cash_withdrawn boolean not null default false,
  occurred_at timestamptz not null default now(),
  created_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

create index if not exists factory_account_expenses_customer_date_idx
  on public.factory_account_expenses (customer_id, occurred_at desc);

alter table public.factory_order_expenses
  add column if not exists expense_type text not null default 'customer_cash';
alter table public.factory_order_expenses
  drop constraint if exists factory_order_expenses_expense_type_check,
  add constraint factory_order_expenses_expense_type_check
    check (expense_type in ('customer_cash', 'treasury_only', 'included_in_price'));
alter table public.factory_cash_transactions
  drop constraint if exists factory_cash_transactions_order_expense_id_fkey,
  add constraint factory_cash_transactions_order_expense_id_fkey
    foreign key (order_expense_id) references public.factory_order_expenses (id) on delete cascade;
drop index if exists public.factory_cash_transactions_order_idx;
create unique index if not exists factory_cash_transactions_order_idx
  on public.factory_cash_transactions (order_id)
  where order_id is not null and order_expense_id is null;
create unique index if not exists factory_cash_transactions_order_expense_idx
  on public.factory_cash_transactions (order_expense_id)
  where order_expense_id is not null;

update public.factory_cash_transactions
set customer_id = null
where order_id is not null and order_expense_id is null;

create index if not exists factory_order_expenses_order_date_idx
  on public.factory_order_expenses (order_id, created_at desc);
create unique index if not exists factory_order_expenses_legacy_order_idx
  on public.factory_order_expenses (order_id) where is_legacy;

insert into public.factory_order_expenses (order_id, description, amount, is_legacy, created_at)
select factory_order.id,
       'مصاريف تشغيل سابقة (رصيد مجمع)',
       factory_order.operational_expenses,
       true,
       factory_order.created_at
from public.orders as factory_order
where factory_order.operational_expenses > 0
  and not exists (
    select 1
    from public.factory_order_expenses as existing_expense
    where existing_expense.order_id = factory_order.id
  )
on conflict (order_id) where is_legacy do nothing;

create or replace function public.read_factory_order_expenses_admin()
returns setof public.factory_order_expenses
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can read model expense entries.';
  end if;
  return query
    select expense.*
    from public.factory_order_expenses as expense
    order by expense.created_at desc;
end;
$$;

create or replace function public.read_factory_client_order_expenses()
returns table (
  id uuid,
  order_id uuid,
  description text,
  amount numeric,
  expense_type text,
  created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_active_factory_role(array['client']) then
    raise exception 'Only active clients can read customer-billed model expenses.';
  end if;

  return query
    select expense.id,
           expense.order_id,
           expense.description,
           expense.amount,
           expense.expense_type,
           expense.created_at
    from public.factory_order_expenses as expense
    join public.orders as factory_order on factory_order.id = expense.order_id
    where expense.expense_type = 'customer_cash'
      and (
        factory_order.client_id = auth.uid()
        or public.owns_factory_client_profile(factory_order.customer_id)
      )
    order by expense.created_at desc;
end;
$$;

drop function if exists public.admin_add_factory_order_expense(uuid, text, numeric);
create or replace function public.admin_add_factory_order_expense(
  requested_order_id uuid,
  requested_description text,
  requested_amount numeric,
  requested_expense_type text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  expense_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can add model expenses.';
  end if;
  if requested_order_id is null
     or length(trim(coalesce(requested_description, ''))) not between 1 and 240
     or requested_amount is null
     or requested_amount <= 0
     or requested_amount > 999999999999.99
     or requested_expense_type is null
     or requested_expense_type not in ('customer_cash', 'treasury_only', 'included_in_price') then
    raise exception 'Enter a valid model, expense type, description, and positive amount.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
    and archived_at is null
  for update;
  if not found then
    raise exception 'The active factory order was not found.';
  end if;

  insert into public.factory_order_expenses (
    order_id, description, amount, expense_type, created_by
  )
  values (
    requested_order_id, trim(requested_description), requested_amount,
    requested_expense_type, auth.uid()
  )
  returning id into expense_id;

  insert into public.factory_cash_transactions (
    customer_id, order_id, order_expense_id, direction, category, description, amount,
    payment_method, occurred_at, created_by
  )
  values (
    case when requested_expense_type = 'customer_cash' then current_order.customer_id else null end,
    requested_order_id, expense_id, 'expense',
    case requested_expense_type
      when 'customer_cash' then 'مصروف خارجي على العميل'
      when 'treasury_only' then 'مصروف تشغيلي من الخزنة'
      else 'مصروف مدمج ضمن سعر القطعة'
    end,
    concat_ws(' · ', current_order.model_name, nullif(trim(current_order.model_number), ''), trim(requested_description)),
    requested_amount, 'نقدي', now(), auth.uid()
  );

  return expense_id;
end;
$$;

drop function if exists public.save_factory_cash_transaction(text, text, text, numeric, text, timestamptz);
drop function if exists public.save_factory_cash_transaction(text, text, text, numeric, text, timestamptz, uuid);
create or replace function public.save_factory_cash_transaction(
  requested_direction text,
  requested_category text,
  requested_description text,
  requested_amount numeric,
  requested_payment_method text,
  requested_occurred_at timestamptz,
  requested_customer_id uuid
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_transaction_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record cash transactions.';
  end if;
  if requested_direction not in ('income', 'expense')
     or length(trim(coalesce(requested_category, ''))) not between 1 and 120
     or requested_amount is null
     or requested_amount <= 0
     or requested_amount > 999999999999.99
     or requested_occurred_at is null
     or (requested_customer_id is not null and requested_direction <> 'expense')
     or (requested_customer_id is not null and not exists (
       select 1 from public.factory_clients where id = requested_customer_id
     ))
     or (requested_customer_id is not null and exists (
       select 1 from public.factory_clients
       where id = requested_customer_id
         and account_period_started_at is not null
         and requested_occurred_at < account_period_started_at
     )) then
    raise exception 'Enter a valid cash direction, category, positive amount, and date.';
  end if;

  insert into public.factory_cash_transactions (
    customer_id, direction, category, description, amount, payment_method, occurred_at, created_by
  )
  values (
    requested_customer_id,
    requested_direction,
    trim(requested_category),
    coalesce(trim(requested_description), ''),
    round(requested_amount, 2),
    coalesce(nullif(trim(requested_payment_method), ''), 'غير محدد'),
    requested_occurred_at,
    auth.uid()
  )
  returning id into saved_transaction_id;

  return saved_transaction_id;
end;
$$;

create or replace function public.save_factory_account_expense(
  requested_customer_id uuid,
  requested_category text,
  requested_description text,
  requested_amount numeric,
  requested_charge_to_customer boolean,
  requested_cash_withdrawn boolean,
  requested_payment_method text,
  requested_occurred_at timestamptz
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_expense_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record account expenses.';
  end if;
  if requested_customer_id is null
     or not exists (
       select 1 from public.factory_clients where id = requested_customer_id
     )
     or length(trim(coalesce(requested_category, ''))) not between 1 and 120
     or length(trim(coalesce(requested_description, ''))) not between 1 and 500
     or requested_amount is null
     or requested_amount <= 0
     or requested_amount > 999999999999.99
     or requested_charge_to_customer is null
     or requested_cash_withdrawn is null
     or requested_occurred_at is null
     or exists (
       select 1
       from public.factory_clients
       where id = requested_customer_id
         and account_period_started_at is not null
         and requested_occurred_at < account_period_started_at
     ) then
    raise exception 'Enter a valid account expense, amount, and date.';
  end if;

  insert into public.factory_account_expenses (
    customer_id, category, description, amount, charge_to_customer,
    cash_withdrawn, occurred_at, created_by
  )
  values (
    requested_customer_id,
    trim(requested_category),
    trim(requested_description),
    round(requested_amount, 2),
    requested_charge_to_customer,
    requested_cash_withdrawn,
    requested_occurred_at,
    auth.uid()
  )
  returning id into saved_expense_id;

  if requested_cash_withdrawn then
    insert into public.factory_cash_transactions (
      customer_id, direction, category, description, amount,
      payment_method, occurred_at, created_by
    )
    values (
      case when requested_charge_to_customer then requested_customer_id else null end,
      'expense',
      trim(requested_category),
      trim(requested_description),
      round(requested_amount, 2),
      coalesce(nullif(trim(requested_payment_method), ''), 'غير محدد'),
      requested_occurred_at,
      auth.uid()
    );
  end if;

  return saved_expense_id;
end;
$$;

create or replace function public.update_factory_cash_transaction(
  requested_transaction_id uuid,
  requested_direction text,
  requested_category text,
  requested_description text,
  requested_amount numeric,
  requested_payment_method text,
  requested_occurred_at timestamptz
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_customer_id uuid;
  current_order_id uuid;
  account_period_start timestamptz;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can edit cash transactions.';
  end if;
  if requested_transaction_id is null
     or requested_direction not in ('income', 'expense')
     or length(trim(coalesce(requested_category, ''))) not between 1 and 120
     or requested_amount is null
     or requested_amount <= 0
     or requested_amount > 999999999999.99
     or requested_occurred_at is null then
    raise exception 'Enter a valid cash direction, category, positive amount, and date.';
  end if;

  select customer_id, order_id
    into current_customer_id, current_order_id
  from public.factory_cash_transactions
  where id = requested_transaction_id
  for update;
  if not found then
    raise exception 'Cash transaction not found.';
  end if;
  if current_order_id is not null then
    raise exception 'Order operating expenses must be changed from the order editor.';
  end if;
  if current_customer_id is not null and requested_direction <> 'expense' then
    raise exception 'A client-account expense cannot be changed to income.';
  end if;
  if current_customer_id is not null then
    select account_period_started_at
      into account_period_start
    from public.factory_clients
    where id = current_customer_id;
    if account_period_start is not null
       and (requested_occurred_at < account_period_start
         or exists (
           select 1
           from public.factory_cash_transactions
           where id = requested_transaction_id
             and occurred_at < account_period_start
         )) then
      raise exception 'Cash transactions in a settled client period are immutable.';
    end if;
  end if;

  update public.factory_cash_transactions
  set direction = requested_direction,
      category = trim(requested_category),
      description = coalesce(trim(requested_description), ''),
      amount = round(requested_amount, 2),
      payment_method = coalesce(nullif(trim(requested_payment_method), ''), 'غير محدد'),
      occurred_at = requested_occurred_at
  where id = requested_transaction_id;
end;
$$;

create or replace function public.read_factory_client_cash_transactions()
returns table (
  id uuid,
  customer_id uuid,
  direction text,
  category text,
  description text,
  amount numeric,
  payment_method text,
  occurred_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_active_factory_role(array['client']) then
    raise exception 'Only active clients can read their account cash entries.';
  end if;

  return query
    select transaction.id,
           transaction.customer_id,
           transaction.direction,
           transaction.category,
           transaction.description,
           transaction.amount,
           transaction.payment_method,
           transaction.occurred_at
    from public.factory_cash_transactions as transaction
    where transaction.customer_id in (
      select customer.id
      from public.factory_clients as customer
      where customer.user_id = auth.uid()
    )
    order by transaction.occurred_at desc;
end;
$$;

drop function if exists public.read_factory_client_fabric_stock();
create function public.read_factory_client_fabric_stock()
returns table (
  fabric_id uuid,
  fabric_name text,
  color_name text,
  color_hex text,
  unit text,
  quantity_available numeric,
  received_at timestamptz,
  updated_at timestamptz,
  movement_id uuid,
  transaction_type text,
  movement_quantity numeric,
  movement_notes text,
  movement_created_at timestamptz
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_active_factory_role(array['client']) then
    raise exception 'Only active clients can read their assigned fabric stock.';
  end if;

  return query
    select fabric.id,
           fabric.name,
           fabric.color_name,
           fabric.color_hex,
           fabric.unit,
           fabric.quantity_available,
           fabric.received_at,
           fabric.updated_at,
           movement.id,
           movement.transaction_type,
           movement.quantity,
           movement.notes,
           movement.created_at
    from public.factory_clients as customer
    join public.factory_fabrics as fabric on fabric.customer_id = customer.id
    left join public.factory_fabric_transactions as movement on movement.fabric_id = fabric.id
    where customer.user_id = auth.uid()
    order by fabric.name, movement.created_at desc nulls last;
end;
$$;

create or replace function public.submit_factory_client_model_request(
  requested_model_name text,
  requested_model_number text,
  requested_quantity integer,
  requested_notes text,
  requested_image_path text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_client_id uuid;
  request_id uuid := gen_random_uuid();
begin
  if not public.has_active_factory_role(array['client']) then
    raise exception 'Only active clients can submit model requests.';
  end if;

  select customer.id
    into matched_client_id
  from public.factory_clients as customer
  where customer.user_id = auth.uid();

  if matched_client_id is null then
    raise exception 'The active client account is not linked to a client profile.';
  end if;
  if requested_quantity is not null and requested_quantity < 0 then
    raise exception 'The requested quantity cannot be negative.';
  end if;
  if length(coalesce(requested_model_name, '')) > 160
     or length(coalesce(requested_model_number, '')) > 100
     or length(coalesce(requested_notes, '')) > 2000 then
    raise exception 'The client model request fields exceed their allowed lengths.';
  end if;
  if requested_image_path is not null
     and requested_image_path not like ('client-submissions/' || auth.uid()::text || '/%') then
    raise exception 'The requested image must be uploaded to the authenticated client folder.';
  end if;

  insert into public.factory_client_model_requests (
    id, client_id, user_id, model_name, model_number, quantity, notes, image_path
  )
  values (
    request_id,
    matched_client_id,
    auth.uid(),
    nullif(trim(requested_model_name), ''),
    nullif(trim(requested_model_number), ''),
    requested_quantity,
    coalesce(trim(requested_notes), ''),
    requested_image_path
  );

  return request_id;
end;
$$;

create or replace function public.guard_factory_financial_history()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  payment_customer_id uuid;
  payment_period_started_at timestamptz;
begin
  if tg_op = 'DELETE'
     and current_setting('factory.reset_in_progress', true) = 'on'
     and public.is_active_factory_admin() then
    return old;
  end if;

  if old.collection = 'settlements' then
    if tg_op = 'UPDATE'
       and (
         public.is_active_factory_admin()
         or current_setting('factory.client_link_sync', true) = 'on'
       )
       and new.id = old.id
       and new.collection = old.collection
       and new.payload = old.payload
       and new.created_at = old.created_at
       and new.updated_at = old.updated_at
       and new.owner_id is distinct from old.owner_id then
      return new;
    end if;
    raise exception 'Settled account history is immutable.';
  end if;

  if old.collection = 'payments'
     and old.payload ->> 'customerId' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    payment_customer_id := (old.payload ->> 'customerId')::uuid;
    select account_period_started_at
      into payment_period_started_at
    from public.factory_clients
    where id = payment_customer_id;
    if payment_period_started_at is not null and old.created_at < payment_period_started_at then
      if tg_op = 'UPDATE'
         and (
           public.is_active_factory_admin()
           or current_setting('factory.client_link_sync', true) = 'on'
         )
         and new.id = old.id
         and new.collection = old.collection
         and new.payload = old.payload
         and new.created_at = old.created_at
         and new.updated_at = old.updated_at
         and new.owner_id is distinct from old.owner_id then
        return new;
      end if;
      raise exception 'Payments in a settled period are immutable.';
    end if;
  end if;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

drop trigger if exists guard_factory_financial_history on public.factory_records;
create trigger guard_factory_financial_history
  before update or delete on public.factory_records
  for each row execute procedure public.guard_factory_financial_history();

-- Backfill records for client profiles linked before account synchronization.
do $$
begin
  perform set_config('factory.client_link_sync', 'on', true);

  update public.orders as factory_order
  set client_id = customer.user_id
  from public.factory_clients as customer
  where customer.id = factory_order.customer_id
    and customer.user_id is not null
    and factory_order.client_id is distinct from customer.user_id;

  update public.factory_records as account_record
  set owner_id = customer.user_id
  from public.factory_clients as customer
  where customer.user_id is not null
    and account_record.collection in ('payments', 'settlements')
    and account_record.owner_id is distinct from customer.user_id
    and (
      account_record.payload ->> 'customerId' = customer.id::text
      or account_record.payload ->> 'customer_id' = customer.id::text
      or account_record.payload ->> 'clientId' = customer.id::text
      or account_record.payload ->> 'client_id' = customer.id::text
    );

  update public.factory_client_model_requests as model_request
  set user_id = customer.user_id
  from public.factory_clients as customer
  where customer.id = model_request.client_id
    and customer.user_id is not null
    and model_request.user_id is distinct from customer.user_id;
end;
$$;

create index if not exists factory_records_collection_created_idx
  on public.factory_records (collection, created_at desc);
create index if not exists factory_records_owner_collection_idx
  on public.factory_records (owner_id, collection);

create table if not exists public.factory_deliveries (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id) on delete restrict,
  customer_id uuid not null references public.factory_clients (id) on delete restrict,
  quantity integer not null check (quantity > 0),
  price_per_piece numeric(12, 2) not null check (price_per_piece >= 0),
  amount numeric(14, 2) generated always as (quantity * price_per_piece) stored,
  recipient_name text not null default '',
  expected_delivery_date date,
  delivered_at timestamptz not null default now(),
  legacy_import boolean not null default false,
  created_at timestamptz not null default now()
);

alter table public.factory_deliveries
  add column if not exists recipient_name text not null default '',
  add column if not exists expected_delivery_date date,
  add column if not exists color_size_data jsonb not null default '[]'::jsonb,
  add column if not exists component_type text not null default 'whole'
    check (component_type in ('whole', 'set', 'tshirt', 'pants')),
  add column if not exists tshirt_quantity integer not null default 0,
  add column if not exists pants_quantity integer not null default 0;

alter table public.users
  add column if not exists job_title text not null default 'عامل إنتاج',
  add column if not exists can_submit_production boolean not null default false;

create or replace function public.is_valid_factory_production_colors(color_list jsonb)
returns boolean
language sql
immutable
parallel safe
set search_path = public
as $$
  select case
    when color_list is null or jsonb_typeof(color_list) <> 'array' then false
    else jsonb_array_length(color_list) > 0
      and not exists (
        select 1
        from jsonb_array_elements(color_list) as color_entry(value)
        where jsonb_typeof(color_entry.value) <> 'object'
          or jsonb_typeof(color_entry.value -> 'hex') <> 'string'
          or coalesce(color_entry.value ->> 'hex', '') !~ '^#[0-9A-Fa-f]{6}$'
          or (color_entry.value ? 'name' and jsonb_typeof(color_entry.value -> 'name') <> 'string')
          or length(coalesce(color_entry.value ->> 'name', '')) > 64
          or (
            color_entry.value ? 'sizes'
            and (
              jsonb_typeof(color_entry.value -> 'sizes') <> 'object'
              or case
                when jsonb_typeof(color_entry.value -> 'sizes') = 'object'
                  then not exists (
                    select 1
                    from jsonb_object_keys(color_entry.value -> 'sizes') as size_key(key)
                  )
                else false
              end
              or exists (
                select 1
                from jsonb_each(
                  case
                    when jsonb_typeof(color_entry.value -> 'sizes') = 'object'
                      then color_entry.value -> 'sizes'
                    else '{}'::jsonb
                  end
                ) as size_entry(key, value)
                where size_entry.key = ''
                  or jsonb_typeof(size_entry.value) <> 'number'
                  or size_entry.value::text !~ '^[1-9][0-9]*$'
                  or (size_entry.value #>> '{}')::numeric > 2147483647
              )
            )
          )
      )
  end;
$$;

create or replace function public.factory_production_colors_match_quantity(color_list jsonb, expected_quantity integer)
returns boolean
language sql
immutable
parallel safe
set search_path = public
as $$
  select case
    when expected_quantity is null or expected_quantity < 1
      or not public.is_valid_factory_production_colors(color_list) then false
    when exists (
      select 1
      from jsonb_array_elements(color_list) as color_entry(value)
      where not (color_entry.value ? 'sizes')
    ) then false
    else coalesce((
      select sum((size_entry.value #>> '{}')::numeric)
      from jsonb_array_elements(color_list) as color_entry(value)
      cross join lateral jsonb_each(color_entry.value -> 'sizes') as size_entry(key, value)
    ), 0) = expected_quantity
  end;
$$;

create table if not exists public.factory_worker_production_submissions (
  id uuid primary key default gen_random_uuid(),
  worker_id uuid references auth.users (id) on delete set null,
  parent_submission_id uuid references public.factory_worker_production_submissions (id) on delete restrict,
  worker_name text not null,
  job_title text not null default 'عامل إنتاج',
  model_name text not null check (length(trim(model_name)) between 1 and 160),
  model_number text not null default '' check (length(model_number) <= 120),
  quantity integer not null check (quantity > 0),
  colors jsonb not null default '[]'::jsonb,
  image_path text,
  notes text not null default '',
  status text not null default 'pending' check (status in ('pending', 'confirmed', 'rejected')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
alter table public.factory_worker_production_submissions
  add column if not exists model_number text not null default '',
  add column if not exists parent_submission_id uuid references public.factory_worker_production_submissions (id) on delete restrict,
  drop constraint if exists factory_worker_production_submissions_model_number_check,
  add constraint factory_worker_production_submissions_model_number_check
    check (length(model_number) <= 120),
  drop constraint if exists factory_worker_production_submissions_parent_not_self_check,
  add constraint factory_worker_production_submissions_parent_not_self_check
    check (parent_submission_id is null or parent_submission_id <> id);
alter table public.factory_worker_production_submissions
  drop constraint if exists factory_worker_production_submissions_colors_check,
  add constraint factory_worker_production_submissions_colors_check
    check (public.is_valid_factory_production_colors(colors));

create table if not exists public.factory_finished_goods (
  id uuid primary key default gen_random_uuid(),
  submission_id uuid not null unique references public.factory_worker_production_submissions (id) on delete restrict,
  order_id uuid references public.orders (id) on delete set null,
  customer_id uuid not null references public.factory_clients (id) on delete restrict,
  model_name text not null check (length(trim(model_name)) between 1 and 160),
  model_number text not null default '' check (length(model_number) <= 120),
  quantity integer not null check (quantity > 0),
  colors jsonb not null default '[]'::jsonb,
  image_path text,
  worker_name text not null,
  confirmed_by uuid references auth.users (id) on delete set null,
  confirmed_at timestamptz not null default now()
);
alter table public.factory_finished_goods
  add column if not exists model_number text not null default '',
  drop constraint if exists factory_finished_goods_model_number_check,
  add constraint factory_finished_goods_model_number_check
    check (length(model_number) <= 120);
alter table public.factory_finished_goods
  drop constraint if exists factory_finished_goods_colors_check,
  add constraint factory_finished_goods_colors_check
    check (public.is_valid_factory_production_colors(colors));
create index if not exists factory_worker_production_submissions_worker_created_idx
  on public.factory_worker_production_submissions (worker_id, created_at desc);
create index if not exists factory_worker_production_submissions_parent_idx
  on public.factory_worker_production_submissions (parent_submission_id);
create index if not exists factory_worker_production_submissions_status_created_idx
  on public.factory_worker_production_submissions (status, created_at desc);
create index if not exists factory_finished_goods_customer_confirmed_idx
  on public.factory_finished_goods (customer_id, confirmed_at desc);

create table if not exists public.factory_worker_order_deliveries (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders (id) on delete restrict,
  worker_id uuid references auth.users (id) on delete set null,
  worker_name text not null,
  quantity integer not null check (quantity > 0),
  color_size_data jsonb not null check (public.factory_production_colors_match_quantity(color_size_data, quantity)),
  status text not null default 'pending' check (status in ('pending', 'confirmed', 'rejected')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.factory_worker_order_deliveries
  add column if not exists worker_id uuid references auth.users (id) on delete set null,
  add column if not exists worker_name text not null default '',
  add column if not exists color_size_data jsonb not null default '[]'::jsonb,
  add column if not exists status text not null default 'pending',
  add column if not exists updated_at timestamptz not null default now();

create unique index if not exists factory_worker_order_deliveries_one_pending_idx
  on public.factory_worker_order_deliveries (order_id)
  where status = 'pending';
create index if not exists factory_worker_order_deliveries_worker_created_idx
  on public.factory_worker_order_deliveries (worker_id, created_at desc);
create index if not exists factory_worker_order_deliveries_order_created_idx
  on public.factory_worker_order_deliveries (order_id, created_at desc);

create or replace function public.factory_order_original_delivery_cells(requested_order_id uuid)
returns table (color_hex text, color_name text, size_name text, original_quantity integer)
language sql
stable
security definer
set search_path = public
as $$
  with source_order as (
    select factory_order.id,
           factory_order.color_size_distribution,
           cutting_stage.color_ply_data
    from public.orders as factory_order
    left join lateral (
      select stage.color_ply_data
      from public.production_stages as stage
      where stage.order_id = factory_order.id
        and stage.stage_name = 'cutting'
      order by stage.updated_at desc
      limit 1
    ) as cutting_stage on true
    where factory_order.id = requested_order_id
  ),
  cutting_sizes as (
    select source_order.id,
           case size_entry.size when 'SX' then 'XS' else size_entry.size end as size_name,
           count(*)::integer as occurrences
    from source_order
    cross join lateral jsonb_array_elements_text(
      case
        when jsonb_typeof(source_order.color_ply_data -> 'sizes') = 'array'
          then source_order.color_ply_data -> 'sizes'
        else '[]'::jsonb
      end
    ) as size_entry(size)
    group by source_order.id, case size_entry.size when 'SX' then 'XS' else size_entry.size end
  ),
  cutting_cells as (
    select source_order.id,
           upper(trim(color_entry.value ->> 'color')) as color_hex,
           coalesce(nullif(trim(color_entry.value ->> 'name'), ''), upper(trim(color_entry.value ->> 'color'))) as color_name,
           cutting_sizes.size_name,
           (
             case
               when coalesce(color_entry.value ->> 'plys', '') ~ '^[0-9]+$'
                    and length(color_entry.value ->> 'plys') <= 10
                    and (color_entry.value ->> 'plys')::numeric * cutting_sizes.occurrences <= 2147483647
                 then ((color_entry.value ->> 'plys')::numeric * cutting_sizes.occurrences)::integer
               else 0
             end
           )::integer as original_quantity
    from source_order
    cross join lateral jsonb_array_elements(
      case
        when jsonb_typeof(source_order.color_ply_data -> 'colors') = 'array'
          then source_order.color_ply_data -> 'colors'
        else '[]'::jsonb
      end
    ) as color_entry(value)
    join cutting_sizes on cutting_sizes.id = source_order.id
    where upper(trim(coalesce(color_entry.value ->> 'color', ''))) ~ '^#[0-9A-F]{6}$'
  ),
  fallback_cells as (
    select source_order.id,
           upper(trim(coalesce(color_entry.value ->> 'color', color_entry.value ->> 'hex'))) as color_hex,
           coalesce(nullif(trim(color_entry.value ->> 'name'), ''),
             upper(trim(coalesce(color_entry.value ->> 'color', color_entry.value ->> 'hex')))) as color_name,
           case size_entry.key when 'SX' then 'XS' else size_entry.key end as size_name,
           case
             when size_entry.value #>> '{}' ~ '^[0-9]+$'
                  and length(size_entry.value #>> '{}') <= 10
                  and (size_entry.value #>> '{}')::numeric <= 2147483647
               then (size_entry.value #>> '{}')::integer
             else 0
           end as original_quantity
    from source_order
    cross join lateral jsonb_array_elements(
      case
        when jsonb_typeof(source_order.color_size_distribution -> 'colors') = 'array'
          then source_order.color_size_distribution -> 'colors'
        else '[]'::jsonb
      end
    ) as color_entry(value)
    cross join lateral jsonb_each(
      case
        when jsonb_typeof(color_entry.value -> 'sizes') = 'object'
          then color_entry.value -> 'sizes'
        else '{}'::jsonb
      end
    ) as size_entry(key, value)
    where upper(trim(coalesce(color_entry.value ->> 'color', color_entry.value ->> 'hex', ''))) ~ '^#[0-9A-F]{6}$'
  ),
  selected_cells as (
    select cutting_cells.color_hex, cutting_cells.color_name, cutting_cells.size_name, cutting_cells.original_quantity
    from cutting_cells
    where cutting_cells.original_quantity > 0
    union all
    select fallback_cells.color_hex, fallback_cells.color_name, fallback_cells.size_name, fallback_cells.original_quantity
    from fallback_cells
    where fallback_cells.original_quantity > 0
      and not exists (select 1 from cutting_cells where cutting_cells.original_quantity > 0)
  )
  select selected_cells.color_hex,
         min(selected_cells.color_name),
         selected_cells.size_name,
         sum(selected_cells.original_quantity)::integer
  from selected_cells
  group by selected_cells.color_hex, selected_cells.size_name;
$$;

create or replace function public.factory_order_worker_delivery_is_valid(
  requested_order_id uuid,
  requested_quantity integer,
  requested_colors jsonb
)
returns boolean
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  requested_cell record;
  original_cell_quantity integer;
  previously_delivered_quantity numeric;
begin
  if requested_order_id is null
     or requested_quantity is null
     or requested_quantity < 1
     or not public.factory_production_colors_match_quantity(requested_colors, requested_quantity) then
    return false;
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id;
  if not found
     or not (
       current_order.status = 'جاهز للتسليم'
       or current_order.partial_delivery_enabled
     )
     or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.customer_id is null
     or current_order.total_pieces <= current_order.delivered_pieces
     or requested_quantity > current_order.total_pieces - current_order.delivered_pieces then
    return false;
  end if;

  if coalesce((
    select sum(delivery.quantity)
    from public.factory_deliveries as delivery
    where delivery.order_id = requested_order_id
  ), 0) <> current_order.delivered_pieces then
    return false;
  end if;

  if exists (
    select 1
    from public.factory_deliveries as delivery
    where delivery.order_id = requested_order_id
      and (
        delivery.legacy_import
        or not public.factory_production_colors_match_quantity(delivery.color_size_data, delivery.quantity)
      )
  ) then
    return false;
  end if;

  if not exists (
    select 1
    from public.factory_order_original_delivery_cells(requested_order_id)
  ) then
    if jsonb_array_length(requested_colors) <> 1
       or requested_colors -> 0 ->> 'hex' <> '#000000'
       or jsonb_object_length(requested_colors -> 0 -> 'sizes') <> 1
       or not ((requested_colors -> 0 -> 'sizes') ? 'الإجمالي') then
      return false;
    end if;
    if exists (
      select 1
      from public.factory_deliveries as delivery
      cross join lateral jsonb_array_elements(delivery.color_size_data) as color_entry(value)
      where delivery.order_id = requested_order_id
        and (
          color_entry.value ->> 'hex' <> '#000000'
          or jsonb_object_length(color_entry.value -> 'sizes') <> 1
          or not ((color_entry.value -> 'sizes') ? 'الإجمالي')
        )
    ) then
      return false;
    end if;
    return true;
  end if;

  for requested_cell in
    select upper(color_entry.value ->> 'hex') as color_hex,
           case size_entry.key when 'SX' then 'XS' else size_entry.key end as size_name,
           sum((size_entry.value #>> '{}')::integer)::integer as quantity
    from jsonb_array_elements(requested_colors) as color_entry(value)
    cross join lateral jsonb_each(color_entry.value -> 'sizes') as size_entry(key, value)
    group by upper(color_entry.value ->> 'hex'),
             case size_entry.key when 'SX' then 'XS' else size_entry.key end
  loop
    select original_quantity
      into original_cell_quantity
    from public.factory_order_original_delivery_cells(requested_order_id) as original_cell
    where original_cell.color_hex = requested_cell.color_hex
      and original_cell.size_name = requested_cell.size_name;
    if not found then
      return false;
    end if;

    select coalesce(sum((size_entry.value #>> '{}')::numeric), 0)
      into previously_delivered_quantity
    from public.factory_deliveries as delivery
    cross join lateral jsonb_array_elements(delivery.color_size_data) as color_entry(value)
    cross join lateral jsonb_each(color_entry.value -> 'sizes') as size_entry(key, value)
    where delivery.order_id = requested_order_id
      and upper(color_entry.value ->> 'hex') = requested_cell.color_hex
      and case size_entry.key when 'SX' then 'XS' else size_entry.key end = requested_cell.size_name;
    if requested_cell.quantity > original_cell_quantity - previously_delivered_quantity then
      return false;
    end if;
  end loop;

  return true;
end;
$$;

create or replace function public.enable_factory_order_partial_delivery(requested_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can enable partial delivery.';
  end if;

  update public.orders
  set partial_delivery_enabled = true
  where id = requested_order_id
    and archived_at is null
    and workflow_archived_at is null
    and total_pieces > delivered_pieces;

  if not found then
    raise exception 'Partial delivery can only be enabled for an active order with remaining quantity.';
  end if;
end;
$$;

drop function if exists public.read_factory_worker_delivery_models();
create or replace function public.read_factory_worker_delivery_models()
returns table (
  order_id uuid,
  model_name text,
  model_number text,
  model_serial bigint,
  factory_model_code text,
  client_model_code text,
  model_image_url text,
  model_image_url_2 text,
  status text,
  delivery_balances jsonb,
  can_submit boolean,
  has_pending_submission boolean,
  has_unallocated_deliveries boolean,
  partial_delivery_enabled boolean
)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_active_factory_role(array['worker', 'cutting', 'sewing'])
     or not exists (
       select 1 from public.users
       where id = auth.uid() and can_submit_production
     ) then
    raise exception 'Production delivery permission is required.';
  end if;

  return query
  select factory_order.id,
         factory_order.model_name,
         factory_order.model_number,
         factory_order.model_serial,
         factory_order.factory_model_code,
         factory_order.client_model_code,
         factory_order.model_image_url,
         factory_order.model_image_url_2,
         factory_order.status,
         coalesce(
           balance_data.delivery_balances,
           case
             when factory_order.total_pieces > factory_order.delivered_pieces
               and not exists (
                 select 1
                 from public.factory_order_original_delivery_cells(factory_order.id)
               )
               then jsonb_build_array(jsonb_build_object(
                 'hex', '#000000',
                 'name', 'الإجمالي',
                 'sizes', jsonb_build_array(jsonb_build_object(
                   'size', 'الإجمالي',
                   'delivered', factory_order.delivered_pieces,
                   'remaining', factory_order.total_pieces - factory_order.delivered_pieces
                 ))
               ))
             else '[]'::jsonb
           end
         ),
         (
           factory_order.status = 'جاهز للتسليم'
           or factory_order.partial_delivery_enabled
         )
           and factory_order.delivered_pieces < factory_order.total_pieces
           and not coalesce(pending_data.has_pending_submission, false)
           and not coalesce(unallocated_data.has_unallocated_deliveries, false),
         coalesce(pending_data.has_pending_submission, false),
         coalesce(unallocated_data.has_unallocated_deliveries, false),
         factory_order.partial_delivery_enabled
  from public.orders as factory_order
  left join lateral (
    select jsonb_agg(
      jsonb_build_object(
        'hex', color_cells.color_hex,
        'name', color_cells.color_name,
        'sizes', color_cells.sizes
      ) order by color_cells.color_hex
    ) as delivery_balances
    from (
      select original_cell.color_hex,
             min(original_cell.color_name) as color_name,
             jsonb_agg(
               jsonb_build_object(
                 'size', original_cell.size_name,
                 'delivered', delivered_cell.quantity,
                 'remaining', greatest(original_cell.original_quantity - delivered_cell.quantity, 0)
               ) order by original_cell.size_name
             ) as sizes
      from public.factory_order_original_delivery_cells(factory_order.id) as original_cell
      cross join lateral (
        select least(coalesce(sum((size_entry.value #>> '{}')::numeric), 0), 2147483647)::integer as quantity
        from public.factory_deliveries as delivery
        cross join lateral jsonb_array_elements(
          case when jsonb_typeof(delivery.color_size_data) = 'array'
            then delivery.color_size_data else '[]'::jsonb end
        ) as color_entry(value)
        cross join lateral jsonb_each(
          case when jsonb_typeof(color_entry.value -> 'sizes') = 'object'
            then color_entry.value -> 'sizes' else '{}'::jsonb end
        ) as size_entry(key, value)
        where delivery.order_id = factory_order.id
          and upper(color_entry.value ->> 'hex') = original_cell.color_hex
          and case size_entry.key when 'SX' then 'XS' else size_entry.key end = original_cell.size_name
          and (size_entry.value #>> '{}') ~ '^[0-9]+$'
          and length(size_entry.value #>> '{}') <= 10
          and (size_entry.value #>> '{}')::numeric <= 2147483647
      ) as delivered_cell
      group by original_cell.color_hex
    ) as color_cells
  ) as balance_data on true
  left join lateral (
    select exists (
      select 1
      from public.factory_worker_order_deliveries as submission
      where submission.order_id = factory_order.id and submission.status = 'pending'
    ) as has_pending_submission
  ) as pending_data on true
  left join lateral (
    select exists (
      select 1
      from public.factory_deliveries as delivery
      where delivery.order_id = factory_order.id
        and (
          delivery.legacy_import
          or not public.factory_production_colors_match_quantity(delivery.color_size_data, delivery.quantity)
        )
    ) as has_unallocated_deliveries
  ) as unallocated_data on true
  where factory_order.archived_at is null
    and factory_order.workflow_archived_at is null
    and (
      factory_order.status = 'جاهز للتسليم'
      or (
        factory_order.status = 'تم التسليم'
        and exists (
          select 1
          from public.factory_worker_order_deliveries as own_submission
          where own_submission.order_id = factory_order.id
            and own_submission.worker_id = auth.uid()
        )
      )
      or factory_order.partial_delivery_enabled
    )
  order by factory_order.created_at desc;
end;
$$;

create or replace function public.submit_factory_worker_order_delivery(
  requested_order_id uuid,
  requested_quantity integer,
  requested_colors jsonb
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  current_worker public.users%rowtype;
  saved_submission_id uuid;
begin
  if not public.has_active_factory_role(array['worker', 'cutting', 'sewing'])
     or not exists (
       select 1 from public.users
       where id = auth.uid() and can_submit_production
     ) then
    raise exception 'Production delivery permission is required.';
  end if;

  select *
    into current_worker
  from public.users
  where id = auth.uid()
  for key share;
  if not found then
    raise exception 'Worker account not found.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found
     or not public.factory_order_worker_delivery_is_valid(
       requested_order_id, requested_quantity, requested_colors
     ) then
    raise exception 'The delivery quantity, order status, or color/size allocation is no longer valid.';
  end if;

  insert into public.factory_worker_order_deliveries (
    order_id, worker_id, worker_name, quantity, color_size_data, status
  )
  values (
    current_order.id, current_worker.id,
    coalesce(nullif(trim(current_worker.name), ''), current_worker.registration_name, 'عامل'),
    requested_quantity, requested_colors, 'pending'
  )
  returning id into saved_submission_id;
  return saved_submission_id;
end;
$$;

create or replace function public.confirm_factory_worker_order_delivery(requested_submission_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  current_submission public.factory_worker_order_deliveries%rowtype;
  current_order public.orders%rowtype;
  saved_delivery_id uuid;
  updated_delivered_quantity integer;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can confirm worker deliveries.';
  end if;

  select *
    into current_submission
  from public.factory_worker_order_deliveries
  where id = requested_submission_id
  for update;
  if not found or current_submission.status <> 'pending' then
    raise exception 'Worker delivery is no longer pending review.';
  end if;

  select *
    into current_order
  from public.orders
  where id = current_submission.order_id
  for update;
  if not found
     or not public.factory_order_worker_delivery_is_valid(
       current_order.id, current_submission.quantity, current_submission.color_size_data
     ) then
    raise exception 'The order changed or the delivery allocation is no longer valid.';
  end if;

  insert into public.factory_deliveries (
    order_id, customer_id, quantity, price_per_piece, recipient_name,
    expected_delivery_date, color_size_data
  )
  values (
    current_order.id, current_order.customer_id, current_submission.quantity,
    current_order.price_per_piece, current_submission.worker_name,
    current_order.expected_delivery_date, current_submission.color_size_data
  )
  returning id into saved_delivery_id;

  updated_delivered_quantity := current_order.delivered_pieces + current_submission.quantity;
  update public.orders
  set delivered_pieces = updated_delivered_quantity,
      status = case
        when updated_delivered_quantity >= current_order.total_pieces then 'تم التسليم'
        else current_order.status
      end
  where id = current_order.id;

  update public.production_stages
  set target_quantity = greatest(target_quantity, updated_delivered_quantity),
      completed_quantity = updated_delivered_quantity,
      status = case when updated_delivered_quantity >= current_order.total_pieces then 'مكتمل' else status end,
      updated_at = now()
  where order_id = current_order.id and stage_name = 'delivery';

  update public.factory_worker_order_deliveries
  set status = 'confirmed', updated_at = now()
  where id = current_submission.id;
  return saved_delivery_id;
end;
$$;

create or replace function public.record_factory_component_delivery(
  requested_order_id uuid,
  requested_component_type text,
  requested_tshirt_quantity integer,
  requested_pants_quantity integer,
  requested_recipient_name text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  component_type text;
  tshirt_quantity integer := greatest(coalesce(requested_tshirt_quantity, 0), 0);
  pants_quantity integer := greatest(coalesce(requested_pants_quantity, 0), 0);
  delivery_quantity integer;
  delivered_components jsonb;
  saved_delivery_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record component deliveries.';
  end if;
  component_type := case
    when requested_component_type in ('whole', 'set') then 'set'
    when requested_component_type = 'tshirt' then 'tshirt'
    when requested_component_type = 'pants' then 'pants'
    else ''
  end;
  if component_type = '' then
    raise exception 'Choose a valid delivery component: full set, T-shirt, or pants.';
  end if;
  if component_type = 'set' then
    if tshirt_quantity <= 0 or pants_quantity <= 0 then
      raise exception 'A complete set requires both T-shirt and pants quantities.';
    end if;
    tshirt_quantity := least(tshirt_quantity, pants_quantity);
    pants_quantity := tshirt_quantity;
  elsif component_type = 'tshirt' then
    pants_quantity := 0;
    if tshirt_quantity <= 0 then raise exception 'Enter a positive T-shirt quantity.'; end if;
  elsif component_type = 'pants' then
    tshirt_quantity := 0;
    if pants_quantity <= 0 then raise exception 'Enter a positive pants quantity.'; end if;
  end if;
  if length(trim(coalesce(requested_recipient_name, ''))) = 0 then
    raise exception 'A recipient name is required.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق') then
    raise exception 'The order is unavailable for component delivery.';
  end if;

  delivered_components := coalesce(current_order.delivered_components, '{"tshirt":0,"pants":0}'::jsonb);
  delivered_components := jsonb_set(
    jsonb_set(delivered_components, '{tshirt}',
      to_jsonb(coalesce((delivered_components ->> 'tshirt')::integer, 0) + tshirt_quantity)),
    '{pants}',
    to_jsonb(coalesce((delivered_components ->> 'pants')::integer, 0) + pants_quantity)
  );

  delivery_quantity := greatest(tshirt_quantity, pants_quantity);
  insert into public.factory_deliveries (
    order_id, customer_id, quantity, price_per_piece, recipient_name,
    expected_delivery_date, component_type, tshirt_quantity, pants_quantity
  )
  values (
    current_order.id, current_order.customer_id, delivery_quantity,
    current_order.price_per_piece, trim(requested_recipient_name),
    current_order.expected_delivery_date, component_type, tshirt_quantity, pants_quantity
  )
  returning id into saved_delivery_id;

  update public.orders
  set delivered_components = delivered_components,
      delivered_pieces = greatest(
        delivered_pieces,
        coalesce((delivered_components ->> 'tshirt')::integer, 0),
        coalesce((delivered_components ->> 'pants')::integer, 0)
      )
  where id = current_order.id;

  update public.production_stages
  set completed_quantity = greatest(completed_quantity, (
    select greatest(
      coalesce((delivered_components ->> 'tshirt')::integer, 0),
      coalesce((delivered_components ->> 'pants')::integer, 0)
    )
  )),
  updated_at = now()
  where order_id = current_order.id
    and stage_name = 'delivery';

  return saved_delivery_id;
end;
$$;

create or replace function public.reject_factory_worker_order_delivery(requested_submission_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can reject worker deliveries.';
  end if;
  update public.factory_worker_order_deliveries
  set status = 'rejected', updated_at = now()
  where id = requested_submission_id and status = 'pending';
  if not found then
    raise exception 'Worker delivery is no longer pending review.';
  end if;
end;
$$;

create table if not exists public.factory_fabrics (
  id uuid primary key default gen_random_uuid(),
  stock_scope text not null default 'owner' check (stock_scope in ('owner', 'incoming')),
  customer_id uuid references public.factory_clients (id) on delete set null,
  name text not null check (length(trim(name)) between 1 and 120),
  fabric_type text not null default '',
  color_name text not null default '',
  color_hex text not null default '#FFFFFF' check (color_hex ~ '^#[0-9A-Fa-f]{6}$'),
  unit text not null check (unit in ('متر', 'توب')),
  quantity_available numeric(14, 3) not null default 0 check (quantity_available >= 0),
  received_at timestamptz,
  received_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.factory_fabrics
  add column if not exists stock_scope text not null default 'owner',
  add column if not exists customer_id uuid references public.factory_clients (id) on delete set null,
  add column if not exists received_at timestamptz,
  add column if not exists received_by uuid references auth.users (id) on delete set null;

alter table public.factory_fabrics
  drop constraint if exists factory_fabrics_unit_check;

do $$
begin
  if exists (
    select 1
    from public.factory_fabrics
    where unit not in ('متر', 'توب', 'طوب', 'ثوب')
  ) then
    raise exception 'Fabric inventory contains unsupported units. Reconcile those stock records manually before rerunning the schema; quantities were not converted.';
  end if;
end;
$$;

-- Normalize values saved by earlier UI/schema versions.
update public.factory_fabrics
set unit = 'توب'
where unit in ('طوب', 'ثوب');

alter table public.factory_fabrics drop column if exists color_number;

alter table public.factory_fabrics
  add constraint factory_fabrics_unit_check
    check (unit in ('متر', 'توب'));

create table if not exists public.factory_cutting_stories (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid references public.factory_clients (id) on delete set null,
  customer_name text not null,
  submitted_by uuid references auth.users (id) on delete set null,
  submitted_by_name text not null,
  model_name text not null,
  model_number text not null default '',
  source_order_id uuid references public.orders (id) on delete set null,
  factory_model_code text not null default '',
  size_data jsonb not null check (jsonb_typeof(size_data) = 'object'),
  color_ply_data jsonb not null check (jsonb_typeof(color_ply_data) = 'object'),
  total_pieces integer not null check (total_pieces > 0),
  ply_count integer not null check (ply_count > 0),
  fabric text not null,
  fabric_details text not null default '',
  fabric_id uuid references public.factory_fabrics (id) on delete restrict,
  fabric_quantity numeric(14, 3) not null check (fabric_quantity > 0),
  bolt_count integer not null default 0 check (bolt_count >= 0),
  fabric_unit text not null check (fabric_unit in ('متر', 'توب')),
  fabric_lines jsonb not null default '[]'::jsonb check (jsonb_typeof(fabric_lines) = 'array'),
  technical_notes text not null default '',
  model_image_url text default '',
  status text not null default 'pending' check (status in ('pending', 'added_to_models', 'sent_to_sewing', 'rejected')),
  approved_order_id uuid references public.orders (id) on delete set null,
  approved_action text check (approved_action in ('add_to_models', 'send_to_sewing')),
  approved_by uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now(),
  approved_at timestamptz
);

alter table public.factory_cutting_stories
  add column if not exists customer_name text not null default '',
  add column if not exists source_order_id uuid references public.orders (id) on delete set null,
  add column if not exists factory_model_code text not null default '',
  add column if not exists fabric_details text not null default '',
  add column if not exists fabric_lines jsonb not null default '[]'::jsonb,
  add column if not exists approved_order_id uuid references public.orders (id) on delete set null,
  add column if not exists approved_action text,
  add column if not exists approved_by uuid references auth.users (id) on delete set null,
  add column if not exists approved_at timestamptz,
  add column if not exists set_component text not null default 'whole',
  add column if not exists set_group_id uuid,
  add column if not exists set_order_id uuid references public.orders (id) on delete set null,
  add column if not exists component_cutting_data jsonb not null default '{}'::jsonb
    check (jsonb_typeof(component_cutting_data) = 'object'),
  add column if not exists rejected_by uuid references auth.users (id) on delete set null,
  add column if not exists rejected_at timestamptz;
alter table public.factory_cutting_stories
  drop constraint if exists factory_cutting_stories_fabric_lines_check,
  add constraint factory_cutting_stories_fabric_lines_check
    check (jsonb_typeof(fabric_lines) = 'array');
alter table public.factory_cutting_stories
  alter column model_image_url drop not null,
  drop constraint if exists factory_cutting_stories_status_check,
  add constraint factory_cutting_stories_status_check
    check (status in ('pending', 'added_to_models', 'sent_to_sewing', 'rejected'));

create table if not exists public.factory_cutting_requests (
  id uuid primary key default gen_random_uuid(),
  source_order_id uuid references public.orders (id) on delete restrict,
  catalog_model_id uuid references public.factory_model_catalog (id) on delete restrict,
  customer_id uuid not null references public.factory_clients (id) on delete restrict,
  requested_by uuid references auth.users (id) on delete set null,
  status text not null default 'pending' check (status in ('pending', 'submitted', 'cancelled')),
  completed_story_id uuid references public.factory_cutting_stories (id) on delete set null,
  fabric_id uuid references public.factory_fabrics (id) on delete restrict,
  roll_details jsonb not null default '[]'::jsonb check (jsonb_typeof(roll_details) = 'array'),
  operational_notes text not null default '',
  created_at timestamptz not null default now(),
  submitted_at timestamptz
);
alter table public.factory_cutting_requests
  alter column source_order_id drop not null,
  add column if not exists catalog_model_id uuid references public.factory_model_catalog (id) on delete restrict,
  drop constraint if exists factory_cutting_requests_model_source_check,
  add constraint factory_cutting_requests_model_source_check
    check ((source_order_id is null) <> (catalog_model_id is null));
create index if not exists factory_cutting_requests_status_created_idx
  on public.factory_cutting_requests (status, created_at desc);

create table if not exists public.factory_cutting_request_reservations (
  request_id uuid not null references public.factory_cutting_requests (id) on delete cascade,
  fabric_id uuid not null references public.factory_fabrics (id) on delete restrict,
  quantity numeric(14, 3) not null check (quantity > 0),
  created_at timestamptz not null default now(),
  primary key (request_id, fabric_id)
);
create index if not exists factory_cutting_request_reservations_fabric_idx
  on public.factory_cutting_request_reservations (fabric_id);

alter table public.factory_cutting_requests
  add column if not exists completed_story_id uuid references public.factory_cutting_stories (id) on delete set null,
  add column if not exists fabric_id uuid references public.factory_fabrics (id) on delete restrict,
  add column if not exists roll_details jsonb not null default '[]'::jsonb,
  add column if not exists operational_notes text not null default '';
alter table public.factory_cutting_stories
  add column if not exists cutting_request_id uuid references public.factory_cutting_requests (id) on delete set null,
  add column if not exists catalog_model_id uuid references public.factory_model_catalog (id) on delete set null,
  add column if not exists archived_at timestamptz;
alter table public.factory_cutting_requests
  add column if not exists archived_at timestamptz;

update public.factory_cutting_stories as story
set factory_model_code = catalog_model.factory_model_code
from public.factory_model_catalog as catalog_model
where story.catalog_model_id = catalog_model.id;

update public.factory_cutting_stories as story
set factory_model_code = factory_order.factory_model_code
from public.orders as factory_order
where story.source_order_id = factory_order.id
  and factory_order.factory_model_code is not null;

update public.orders as repeated_order
set parent_order_id = coalesce(source_order.parent_order_id, source_order.id),
    factory_model_catalog_id = source_order.factory_model_catalog_id,
    model_serial = source_order.model_serial,
    factory_model_code = source_order.factory_model_code
from public.factory_cutting_stories as story
join public.orders as source_order on source_order.id = story.source_order_id
where story.approved_order_id = repeated_order.id
  and repeated_order.id <> source_order.id
  and (
    repeated_order.parent_order_id is distinct from coalesce(source_order.parent_order_id, source_order.id)
    or repeated_order.factory_model_catalog_id is distinct from source_order.factory_model_catalog_id
    or repeated_order.model_serial is distinct from source_order.model_serial
    or repeated_order.factory_model_code is distinct from source_order.factory_model_code
  );

update public.orders as repeated_order
set factory_model_catalog_id = catalog_model.id,
    model_serial = null,
    factory_model_code = catalog_model.factory_model_code
from public.factory_cutting_stories as story
join public.factory_model_catalog as catalog_model on catalog_model.id = story.catalog_model_id
where story.approved_order_id = repeated_order.id
  and (
    repeated_order.factory_model_catalog_id is distinct from catalog_model.id
    or repeated_order.model_serial is not null
    or repeated_order.factory_model_code is distinct from catalog_model.factory_model_code
  );

create or replace function public.replace_factory_cutting_request_reservations(
  requested_request_id uuid,
  requested_customer_id uuid,
  requested_roll_details jsonb
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  selection record;
  stock_item public.factory_fabrics%rowtype;
  other_reserved numeric(14, 3);
  first_fabric_id uuid;
begin
  if requested_request_id is null
     or requested_customer_id is null
     or jsonb_typeof(coalesce(requested_roll_details, '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(requested_roll_details, '[]'::jsonb)) > 100 then
    raise exception 'Enter valid fabric reservation details.';
  end if;

  delete from public.factory_cutting_request_reservations
  where request_id = requested_request_id;

  for selection in
    select (entry.value ->> 'fabric_id')::uuid as fabric_id,
           sum((entry.value ->> 'quantity')::numeric) as quantity
    from jsonb_array_elements(coalesce(requested_roll_details, '[]'::jsonb)) as entry(value)
    where entry.value ? 'fabric_id'
    group by (entry.value ->> 'fabric_id')::uuid
    order by (entry.value ->> 'fabric_id')::uuid
  loop
    if selection.fabric_id is null
       or selection.quantity is null
       or selection.quantity <= 0
       or selection.quantity > 99999999999.999 then
      raise exception 'Choose a stock fabric and enter a positive quantity.';
    end if;

    select * into stock_item
    from public.factory_fabrics
    where id = selection.fabric_id
    for update;
    if not found
       or stock_item.stock_scope <> 'incoming'
       or stock_item.customer_id is distinct from requested_customer_id
       or stock_item.unit not in ('متر', 'توب') then
      raise exception 'A selected fabric is not available in this customer''s incoming stock.';
    end if;
    if stock_item.unit = 'توب' and selection.quantity <> trunc(selection.quantity) then
      raise exception 'The reserved quantity for a fabric measured in توب must be a whole number.';
    end if;

    select coalesce(sum(quantity), 0)
      into other_reserved
    from public.factory_cutting_request_reservations
    where fabric_id = selection.fabric_id;
    if stock_item.quantity_available - other_reserved < selection.quantity then
      raise exception 'The requested fabric quantity exceeds the unreserved stock.';
    end if;

    insert into public.factory_cutting_request_reservations (request_id, fabric_id, quantity)
    values (requested_request_id, selection.fabric_id, selection.quantity);
    first_fabric_id := coalesce(first_fabric_id, selection.fabric_id);
  end loop;

  return first_fabric_id;
end;
$$;

drop function if exists public.admin_create_factory_cutting_request(uuid);
create or replace function public.admin_create_factory_cutting_request(
  requested_source_order_id uuid,
  requested_fabric_id uuid,
  requested_roll_details jsonb,
  requested_operational_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  source_model public.orders%rowtype;
  request_id uuid;
  canonical_fabric_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can create cutting requests.';
  end if;
  if requested_source_order_id is null
     or jsonb_typeof(coalesce(requested_roll_details, '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(requested_roll_details, '[]'::jsonb)) > 100
     or length(coalesce(requested_operational_notes, '')) > 2000 then
    raise exception 'Enter valid optional cutting request details.';
  end if;

  select * into source_model
  from public.orders
  where id = requested_source_order_id
    and customer_id is not null
    and archived_at is null
    and workflow_archived_at is null
    and nullif(trim(factory_model_code), '') is not null
  for key share;
  if not found then
    raise exception 'The registered model or its system code could not be found.';
  end if;
  insert into public.factory_cutting_requests (
    source_order_id, customer_id, requested_by, fabric_id, roll_details, operational_notes
  ) values (
    source_model.id, source_model.customer_id, auth.uid(), null,
    coalesce(requested_roll_details, '[]'::jsonb), coalesce(trim(requested_operational_notes), '')
  ) returning id into request_id;
  canonical_fabric_id := public.replace_factory_cutting_request_reservations(
    request_id, source_model.customer_id, requested_roll_details
  );
  update public.factory_cutting_requests set fabric_id = canonical_fabric_id where id = request_id;

  return request_id;
end;
$$;

drop function if exists public.admin_create_factory_model_cutting_request(uuid);
create or replace function public.admin_create_factory_model_cutting_request(
  requested_catalog_model_id uuid,
  requested_fabric_id uuid,
  requested_roll_details jsonb,
  requested_operational_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  catalog_model public.factory_model_catalog%rowtype;
  request_id uuid;
  canonical_fabric_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can request a new model cut.';
  end if;
  if requested_catalog_model_id is null
     or jsonb_typeof(coalesce(requested_roll_details, '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(requested_roll_details, '[]'::jsonb)) > 100
     or length(coalesce(requested_operational_notes, '')) > 2000 then
    raise exception 'Enter valid optional cutting request details.';
  end if;
  select * into catalog_model
  from public.factory_model_catalog
  where id = requested_catalog_model_id
    and archived_at is null
  for key share;
  if not found then
    raise exception 'The catalog model no longer exists.';
  end if;
  insert into public.factory_cutting_requests (
    catalog_model_id, customer_id, requested_by, fabric_id, roll_details, operational_notes
  ) values (
    catalog_model.id, catalog_model.customer_id, auth.uid(), null,
    coalesce(requested_roll_details, '[]'::jsonb), coalesce(trim(requested_operational_notes), '')
  ) returning id into request_id;
  canonical_fabric_id := public.replace_factory_cutting_request_reservations(
    request_id, catalog_model.customer_id, requested_roll_details
  );
  update public.factory_cutting_requests set fabric_id = canonical_fabric_id where id = request_id;
  return request_id;
end;
$$;

create or replace function public.admin_update_factory_cutting_request(
  requested_request_id uuid,
  requested_fabric_id uuid,
  requested_roll_details jsonb,
  requested_operational_notes text,
  requested_model_image_url text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  cutting_request public.factory_cutting_requests%rowtype;
  canonical_fabric_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update cutting requests.';
  end if;
  if requested_request_id is null
     or jsonb_typeof(coalesce(requested_roll_details, '[]'::jsonb)) <> 'array'
     or jsonb_array_length(coalesce(requested_roll_details, '[]'::jsonb)) > 100
     or length(coalesce(requested_operational_notes, '')) > 2000
     or length(coalesce(requested_model_image_url, '')) > 2000 then
    raise exception 'Enter valid cutting request details.';
  end if;

  select * into cutting_request
  from public.factory_cutting_requests
  where id = requested_request_id
    and archived_at is null
    and status = 'pending'
  for update;
  if not found then
    raise exception 'The active cutting request no longer exists.';
  end if;
  update public.factory_cutting_requests
  set fabric_id = null,
      roll_details = coalesce(requested_roll_details, '[]'::jsonb),
      operational_notes = coalesce(trim(requested_operational_notes), '')
  where id = cutting_request.id;
  canonical_fabric_id := public.replace_factory_cutting_request_reservations(
    cutting_request.id, cutting_request.customer_id, requested_roll_details
  );
  update public.factory_cutting_requests
  set fabric_id = canonical_fabric_id
  where id = cutting_request.id;

  if nullif(trim(coalesce(requested_model_image_url, '')), '') is not null then
    if cutting_request.catalog_model_id is not null then
      update public.factory_model_catalog
      set model_image_url = trim(requested_model_image_url)
      where id = cutting_request.catalog_model_id;
    else
      update public.orders
      set model_image_url = trim(requested_model_image_url)
      where id = cutting_request.source_order_id;
    end if;
  end if;
end;
$$;

create or replace function public.admin_update_factory_model_image(
  requested_model_id uuid,
  requested_model_image_url text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  model_updated boolean := false;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update model images.';
  end if;
  if requested_model_id is null
     or length(trim(coalesce(requested_model_image_url, ''))) not between 1 and 2000 then
    raise exception 'A valid model and image URL are required.';
  end if;

  update public.factory_model_catalog
  set model_image_url = trim(requested_model_image_url)
  where id = requested_model_id
    and archived_at is null;
  model_updated := found;
  if not model_updated then
    update public.orders
    set model_image_url = trim(requested_model_image_url)
    where id = requested_model_id
      and factory_model_catalog_id is null
      and parent_order_id is null
      and archived_at is null
      and workflow_archived_at is null;
    model_updated := found;
  end if;
  if not model_updated then
    raise exception 'The active catalog model no longer exists.';
  end if;
end;
$$;

create or replace function public.reconcile_factory_model_serial_sequence()
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  highest_serial bigint;
begin
  perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));
  select greatest(
    coalesce((
      select max(factory_order.model_serial)
      from public.orders as factory_order
      where factory_order.factory_model_catalog_id is null
        and factory_order.parent_order_id is null
    ), 0),
    coalesce((select max(catalog_model.model_serial) from public.factory_model_catalog as catalog_model), 0)
  )
  into highest_serial;

  perform setval(
    'public.factory_model_serial_seq',
    greatest(highest_serial, 1),
    highest_serial > 0
  );
end;
$$;
revoke all on function public.reconcile_factory_model_serial_sequence() from public, anon, authenticated;

create or replace function public.admin_delete_factory_model_catalog(requested_model_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  catalog_model public.factory_model_catalog%rowtype;
  has_protected_history boolean;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete or archive factory models.';
  end if;
  if requested_model_id is null then
    raise exception 'A valid catalog model is required.';
  end if;

  select * into catalog_model
  from public.factory_model_catalog
  where id = requested_model_id
  for update;
  if not found then
    raise exception 'The catalog model no longer exists.';
  end if;
  perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));

  select
    (to_jsonb(catalog_model)->>'merged_into_order_id') is not null
    or (to_jsonb(catalog_model)->>'merged_into_catalog_model_id') is not null
    or exists (
      select 1 from public.orders
      where factory_model_catalog_id = catalog_model.id
    )
    or exists (
      select 1 from public.factory_cutting_stories
      where catalog_model_id = catalog_model.id
    )
    or exists (
      select 1 from public.factory_cutting_requests
      where catalog_model_id = catalog_model.id
        and (status <> 'pending' or archived_at is not null or completed_story_id is not null)
    )
  into has_protected_history;

  if not has_protected_history then
    delete from public.factory_cutting_requests
    where catalog_model_id = catalog_model.id;
    delete from public.factory_model_catalog
    where id = catalog_model.id;
    perform public.reconcile_factory_model_serial_sequence();
    return 'deleted';
  end if;

  update public.factory_model_catalog
  set archived_at = coalesce(archived_at, now())
  where id = catalog_model.id;
  update public.factory_cutting_requests
  set archived_at = coalesce(archived_at, now())
  where catalog_model_id = catalog_model.id;
  delete from public.factory_cutting_request_reservations
  where request_id in (
    select id from public.factory_cutting_requests
    where catalog_model_id = catalog_model.id
  );
  update public.factory_cutting_stories
  set archived_at = coalesce(archived_at, now())
  where catalog_model_id = catalog_model.id;
  return 'archived';
end;
$$;

create or replace function public.admin_delete_factory_cutting_request(requested_request_id uuid)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  cutting_request public.factory_cutting_requests%rowtype;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete or archive cutting requests.';
  end if;
  if requested_request_id is null then
    raise exception 'A valid cutting request is required.';
  end if;

  select * into cutting_request
  from public.factory_cutting_requests
  where id = requested_request_id
  for update;
  if not found then
    raise exception 'The cutting request no longer exists.';
  end if;

  if cutting_request.status = 'pending'
     and cutting_request.completed_story_id is null
     and not exists (
       select 1 from public.factory_cutting_stories
       where cutting_request_id = cutting_request.id
     ) then
    delete from public.factory_cutting_requests
    where id = cutting_request.id;
    return 'deleted';
  end if;

  update public.factory_cutting_requests
  set archived_at = coalesce(archived_at, now())
  where id = cutting_request.id;
  if cutting_request.status = 'pending' then
    delete from public.factory_cutting_request_reservations
    where request_id = cutting_request.id;
  end if;
  return 'archived';
end;
$$;

create or replace function public.admin_archive_factory_order(requested_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can archive factory orders.';
  end if;
  if requested_order_id is null then
    raise exception 'A valid factory order is required.';
  end if;

  update public.orders
  set workflow_archived_at = coalesce(workflow_archived_at, now())
  where id = requested_order_id
    and workflow_archived_at is null;
  update public.factory_cutting_stories
  set archived_at = coalesce(archived_at, now())
  where source_order_id = requested_order_id
     or approved_order_id = requested_order_id;
  update public.factory_cutting_requests
  set archived_at = coalesce(archived_at, now())
  where source_order_id = requested_order_id;
  delete from public.factory_cutting_request_reservations
  where request_id in (
    select id from public.factory_cutting_requests
    where source_order_id = requested_order_id
  );
  if not found then
    perform 1 from public.orders where id = requested_order_id;
    if not found then
      raise exception 'Factory order not found.';
    end if;
  end if;
end;
$$;

create index if not exists factory_cutting_stories_status_created_idx
  on public.factory_cutting_stories (status, created_at desc);

update public.production_stages as stage
set fabric_details = story.fabric_details
from public.factory_cutting_stories as story
where stage.order_id = story.approved_order_id
  and stage.stage_name = 'cutting'
  and stage.fabric_details = ''
  and coalesce(story.fabric_details, '') <> '';

alter table public.factory_fabrics
  drop constraint if exists factory_fabrics_stock_scope_check,
  add constraint factory_fabrics_stock_scope_check
    check (stock_scope in ('owner', 'incoming'));

create table if not exists public.factory_fabric_transactions (
  id uuid primary key default gen_random_uuid(),
  fabric_id uuid not null references public.factory_fabrics (id) on delete restrict,
  order_id uuid references public.orders (id) on delete set null,
  transaction_type text not null check (transaction_type in ('receipt', 'withdrawal', 'return', 'adjustment_in', 'adjustment_out')),
  quantity numeric(14, 3) not null check (quantity > 0),
  notes text not null default '',
  actor_id uuid references auth.users (id) on delete set null,
  created_at timestamptz not null default now()
);

alter table public.factory_fabric_transactions
  drop constraint if exists factory_fabric_transactions_transaction_type_check,
  add constraint factory_fabric_transactions_transaction_type_check
    check (transaction_type in ('receipt', 'withdrawal', 'return', 'adjustment_in', 'adjustment_out'));

create table if not exists public.factory_live_signals (
  id text primary key,
  order_id uuid,
  client_id uuid,
  worker_id uuid,
  client_record_id uuid,
  signal_type text not null check (signal_type in ('order', 'stage', 'client')),
  changed_at timestamptz not null default now()
);

alter table public.factory_live_signals
  alter column order_id drop not null,
  add column if not exists client_id uuid,
  add column if not exists worker_id uuid,
  add column if not exists client_record_id uuid,
  drop constraint if exists factory_live_signals_signal_type_check,
  add constraint factory_live_signals_signal_type_check
    check (signal_type in ('order', 'stage', 'client'));

create or replace function public.admin_link_factory_staff_account(
  requested_profile_user_id uuid,
  requested_pending_user_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  staff_profile public.users%rowtype;
  pending_profile public.users%rowtype;
  workforce_profile_id uuid;
  workforce_profile_payload jsonb;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only an active factory admin may link staff accounts.';
  end if;
  if requested_profile_user_id is null
    or requested_pending_user_id is null
    or requested_profile_user_id = requested_pending_user_id then
    raise exception 'Choose two different staff profiles.';
  end if;

  select *
    into staff_profile
  from public.users
  where id = requested_profile_user_id
  for update;
  if not found
    or staff_profile.status <> 'active'
    or staff_profile.role not in ('worker', 'cutting', 'sewing') then
    raise exception 'The selected staff profile is not active.';
  end if;

  select *
    into pending_profile
  from public.users
  where id = requested_pending_user_id
  for update;
  if not found
    or pending_profile.status <> 'pending'
    or pending_profile.role is not null then
    raise exception 'The new login is no longer pending.';
  end if;

  select id, payload
    into workforce_profile_id, workforce_profile_payload
  from public.factory_records
  where collection = 'workforce_profiles'
    and (
      payload ->> 'linkedUserId' = requested_profile_user_id::text
      or payload ->> 'workerId' = requested_profile_user_id::text
    )
    and coalesce(nullif(payload ->> 'deletedAt', ''), '') = ''
  order by (payload ->> 'linkedUserId' = requested_profile_user_id::text) desc, created_at
  limit 1
  for update;

  update public.production_stages
  set worker_id = requested_pending_user_id,
      updated_at = now()
  where worker_id = requested_profile_user_id;

  update public.factory_records
  set owner_id = requested_pending_user_id,
      updated_at = now()
  where owner_id = requested_profile_user_id;

  update public.factory_worker_production_submissions
  set worker_id = requested_pending_user_id,
      updated_at = now()
  where worker_id = requested_profile_user_id;

  update public.factory_live_signals
  set worker_id = requested_pending_user_id
  where worker_id = requested_profile_user_id;

  if workforce_profile_id is not null then
    update public.factory_records
    set owner_id = requested_pending_user_id,
        payload = payload || jsonb_build_object(
          'linkedUserId', requested_pending_user_id,
          'registeredName', coalesce(
            nullif(trim(pending_profile.registration_name), ''),
            pending_profile.name
          ),
          'registeredPhone', coalesce(
            nullif(trim(pending_profile.registration_phone), ''),
            pending_profile.phone,
            ''
          )
        ),
        updated_at = now()
    where id = workforce_profile_id;
  end if;

  update public.users
  set name = coalesce(
        nullif(trim(workforce_profile_payload ->> 'employeeName'), ''),
        staff_profile.name
      ),
      phone = coalesce(
        nullif(trim(workforce_profile_payload ->> 'phone'), ''),
        staff_profile.phone,
        ''
      ),
      registration_name = coalesce(
        nullif(trim(pending_profile.registration_name), ''),
        pending_profile.name
      ),
      registration_phone = coalesce(
        nullif(trim(pending_profile.registration_phone), ''),
        pending_profile.phone,
        ''
      ),
      role = staff_profile.role,
      status = 'active',
      job_title = staff_profile.job_title,
      can_submit_production = staff_profile.can_submit_production,
      updated_at = now()
  where id = requested_pending_user_id
    and status = 'pending'
    and role is null;
  if not found then
    raise exception 'The new login changed before the staff profile could be linked.';
  end if;

  update public.users
  set role = null,
      status = 'suspended',
      can_submit_production = false,
      updated_at = now()
  where id = requested_profile_user_id;
end;
$$;

revoke all on function public.admin_link_factory_staff_account(uuid, uuid) from public, anon, authenticated;
grant execute on function public.admin_link_factory_staff_account(uuid, uuid) to authenticated;

create table if not exists public.factory_auth_events (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  event_type text not null check (event_type in ('login', 'signup')),
  occurred_at timestamptz not null default now()
);

create or replace function public.record_factory_auth_event(requested_event_type text)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_event_id uuid;
begin
  if auth.uid() is null then
    raise exception 'An authenticated session is required to record this event.';
  end if;
  if requested_event_type is null or requested_event_type not in ('login', 'signup') then
    raise exception 'Unsupported authentication event.';
  end if;

  insert into public.factory_auth_events (user_id, event_type)
  values (auth.uid(), requested_event_type)
  returning id into saved_event_id;
  return saved_event_id;
end;
$$;

create or replace function public.reset_factory_data()
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can reset factory data.';
  end if;

  perform set_config('factory.reset_in_progress', 'on', true);
  delete from public.factory_auth_events where id is not null;
  delete from public.factory_brand_work_payments where id is not null;
  delete from public.factory_brand_fabric_supplier_payments where id is not null;
  delete from public.factory_brand_work_assignments where id is not null;
  delete from public.factory_brand_fabric_purchases where id is not null;
  delete from public.factory_brand_fabric_suppliers where id is not null;
  delete from public.factory_brand_cutting_records where id is not null;
  delete from public.factory_brand_sewing_transfers where id is not null;
  delete from public.factory_brand_cash_transactions where id is not null;
  delete from public.factory_brand_inventory_transactions where id is not null;
  delete from public.factory_brand_model_materials where id is not null;
  delete from public.factory_brand_models where id is not null;
  delete from public.factory_brand_inventory_items where id is not null;
  update public.factory_brand_accounts set updated_at = now() where id = 1;
  delete from public.factory_finished_goods where id is not null;
  delete from public.factory_worker_production_submissions where id is not null;
  delete from public.factory_fabric_transactions where id is not null;
  delete from public.factory_deliveries where id is not null;
  delete from public.factory_account_expenses where id is not null;
  delete from public.factory_cash_transactions where id is not null;
  delete from public.factory_records where id is not null;
  delete from public.factory_cutting_requests where id is not null;
  delete from public.factory_cutting_stories where id is not null;
  delete from public.production_stages where id is not null;
  delete from public.orders where id is not null;
  delete from public.factory_model_catalog where id is not null;
  delete from public.factory_fabrics where id is not null;
  delete from public.factory_clients where id is not null;
  delete from public.factory_live_signals where id is not null;
  delete from public.users
  where id <> auth.uid();
  delete from auth.users
  where id <> auth.uid();
end;
$$;

revoke all on function public.record_factory_auth_event(text) from public, anon, authenticated;
revoke all on function public.reset_factory_data() from public, anon, authenticated;
grant execute on function public.reset_factory_data() to authenticated;

alter table public.factory_fabrics enable row level security;
alter table public.factory_fabric_transactions enable row level security;
alter table public.factory_cutting_request_reservations enable row level security;
alter table public.factory_cutting_stories enable row level security;
alter table public.factory_cutting_requests enable row level security;
alter table public.factory_model_catalog enable row level security;

drop policy if exists "Admins read factory cutting stories" on public.factory_cutting_stories;
create policy "Admins read factory cutting stories"
  on public.factory_cutting_stories for select to authenticated
  using (public.is_active_factory_admin());
drop policy if exists "Admins and cutting supervisors read pending cutting stories" on public.factory_cutting_stories;
create policy "Admins and cutting supervisors read pending cutting stories"
  on public.factory_cutting_stories for select to authenticated
  using (
    public.is_active_factory_admin()
    or (
      public.has_active_factory_role(array['cutting'])
      and status = 'pending'
    )
  );
drop policy if exists "Admins and cutting supervisors read cutting requests" on public.factory_cutting_requests;
create policy "Admins and cutting supervisors read cutting requests"
  on public.factory_cutting_requests for select to authenticated
  using (
    public.is_active_factory_admin()
    or public.has_active_factory_role(array['cutting'])
  );
drop policy if exists "Admins and cutting supervisors read cutting request reservations" on public.factory_cutting_request_reservations;
create policy "Admins and cutting supervisors read cutting request reservations"
  on public.factory_cutting_request_reservations for select to authenticated
  using (
    public.is_active_factory_admin()
    or public.has_active_factory_role(array['cutting'])
  );
drop policy if exists "Admins and cutting supervisors read model catalog" on public.factory_model_catalog;
drop policy if exists "Admins, cutting and sewing supervisors read model catalog" on public.factory_model_catalog;
create policy "Admins, cutting and sewing supervisors read model catalog"
  on public.factory_model_catalog for select to authenticated
  using (
    public.is_active_factory_admin()
    or public.has_active_factory_role(array['cutting'])
    or public.has_active_factory_role(array['sewing'])
  );
alter table public.factory_live_signals enable row level security;
alter table public.factory_auth_events enable row level security;
revoke all on public.factory_fabrics, public.factory_fabric_transactions from public, anon, authenticated;
revoke all on public.factory_cutting_requests from public, anon, authenticated;
revoke all on public.factory_model_catalog from public, anon, authenticated;
revoke all on public.factory_live_signals from public, anon, authenticated;
revoke all on public.factory_auth_events from public, anon, authenticated;

create index if not exists factory_fabrics_scope_name_color_idx
  on public.factory_fabrics (stock_scope, name, color_hex);
create index if not exists factory_fabrics_customer_idx
  on public.factory_fabrics (customer_id, received_at desc)
  where stock_scope = 'incoming';
create index if not exists factory_fabric_transactions_fabric_date_idx
  on public.factory_fabric_transactions (fabric_id, created_at desc);
create index if not exists factory_fabric_transactions_order_idx
  on public.factory_fabric_transactions (order_id, created_at desc);
create index if not exists factory_live_signals_order_idx
  on public.factory_live_signals (order_id);
create index if not exists factory_live_signals_client_idx
  on public.factory_live_signals (client_id)
  where client_id is not null;
create index if not exists factory_live_signals_worker_idx
  on public.factory_live_signals (worker_id)
  where worker_id is not null;
create index if not exists factory_auth_events_date_idx
  on public.factory_auth_events (occurred_at desc);

update public.factory_live_signals as signal
set client_id = factory_order.client_id
from public.orders as factory_order
where signal.client_id is null
  and signal.order_id = factory_order.id;

update public.factory_live_signals as signal
set worker_id = production_stage.worker_id
from public.production_stages as production_stage
where signal.signal_type = 'stage'
  and signal.worker_id is null
  and signal.id = 'stage:' || production_stage.id::text;

create or replace function public.emit_factory_live_signal()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  changed_order_id uuid;
  changed_client_id uuid;
  changed_worker_id uuid;
  signal_key text;
  changed_type text;
begin
  if tg_op = 'DELETE' then
    if tg_table_name = 'orders' then
      changed_order_id := old.id;
      changed_client_id := old.client_id;
      signal_key := 'order:' || old.id::text;
      changed_type := 'order';
    else
      changed_order_id := old.order_id;
      changed_worker_id := old.worker_id;
      select factory_order.client_id
        into changed_client_id
      from public.orders as factory_order
      where factory_order.id = changed_order_id;
      signal_key := 'stage:' || old.id::text;
      changed_type := 'stage';
    end if;
  else
    if tg_table_name = 'orders' then
      changed_order_id := new.id;
      changed_client_id := new.client_id;
      signal_key := 'order:' || new.id::text;
      changed_type := 'order';
    else
      changed_order_id := new.order_id;
      changed_worker_id := new.worker_id;
      select factory_order.client_id
        into changed_client_id
      from public.orders as factory_order
      where factory_order.id = changed_order_id;
      signal_key := 'stage:' || new.id::text;
      changed_type := 'stage';
    end if;
  end if;

  insert into public.factory_live_signals (id, order_id, client_id, worker_id, signal_type, changed_at)
  values (signal_key, changed_order_id, changed_client_id, changed_worker_id, changed_type, now())
  on conflict (id) do update
  set order_id = excluded.order_id,
      client_id = excluded.client_id,
      worker_id = excluded.worker_id,
      signal_type = excluded.signal_type,
      changed_at = excluded.changed_at;
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

revoke all on function public.emit_factory_live_signal() from public, anon, authenticated;

create or replace function public.emit_factory_client_live_signal()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  changed_client_record_id uuid;
  signal_key text;
begin
  if tg_op = 'DELETE' then
    changed_client_record_id := old.id;
  else
    changed_client_record_id := new.id;
  end if;
  signal_key := 'client:' || changed_client_record_id::text;

  insert into public.factory_live_signals (
    id, order_id, client_id, worker_id, client_record_id, signal_type, changed_at
  )
  values (signal_key, null, null, null, changed_client_record_id, 'client', now())
  on conflict (id) do update
  set client_record_id = excluded.client_record_id,
      signal_type = excluded.signal_type,
      changed_at = excluded.changed_at;

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

revoke all on function public.emit_factory_client_live_signal() from public, anon, authenticated;

create or replace function public.emit_factory_cash_client_signal()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  changed_customer_id uuid;
  changed_transaction_id uuid;
  target_client_id uuid;
begin
  if tg_op = 'DELETE' then
    changed_customer_id := old.customer_id;
    changed_transaction_id := old.id;
  else
    changed_customer_id := new.customer_id;
    changed_transaction_id := new.id;
  end if;
  if changed_customer_id is not null then
    select user_id
      into target_client_id
    from public.factory_clients
    where id = changed_customer_id;
    if target_client_id is not null then
      insert into public.factory_live_signals (
        id, client_id, client_record_id, signal_type, changed_at
      )
      values (
        'client-cash:' || changed_transaction_id::text,
        target_client_id,
        changed_transaction_id,
        'client',
        now()
      )
      on conflict (id) do update
      set client_id = excluded.client_id,
          client_record_id = excluded.client_record_id,
          signal_type = excluded.signal_type,
          changed_at = excluded.changed_at;
    end if;
  end if;
  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

revoke all on function public.emit_factory_cash_client_signal() from public, anon, authenticated;

drop trigger if exists emit_factory_order_live_signal on public.orders;
create trigger emit_factory_order_live_signal
  after insert or update or delete on public.orders
  for each row execute procedure public.emit_factory_live_signal();

drop trigger if exists emit_factory_stage_live_signal on public.production_stages;
create trigger emit_factory_stage_live_signal
  after insert or update or delete on public.production_stages
  for each row execute procedure public.emit_factory_live_signal();

drop trigger if exists emit_factory_client_live_signal on public.factory_clients;
create trigger emit_factory_client_live_signal
  after insert or update or delete on public.factory_clients
  for each row execute procedure public.emit_factory_client_live_signal();

drop trigger if exists emit_factory_cash_client_signal on public.factory_cash_transactions;
create trigger emit_factory_cash_client_signal
  after insert or update or delete on public.factory_cash_transactions
  for each row execute procedure public.emit_factory_cash_client_signal();

alter table public.production_stages
  drop constraint if exists production_stages_fabric_id_fkey,
  add constraint production_stages_fabric_id_fkey
    foreign key (fabric_id) references public.factory_fabrics (id) on delete set null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.production_stages'::regclass
      and conname = 'production_stages_fabric_quantity_nonnegative'
  ) then
    alter table public.production_stages
      add constraint production_stages_fabric_quantity_nonnegative
      check (fabric_quantity >= 0);
  end if;
end;
$$;

create or replace function public.save_factory_fabric(
  requested_fabric_id uuid,
  requested_name text,
  requested_type text,
  requested_color_name text,
  requested_color_hex text,
  requested_unit text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_fabric_id uuid;
  current_unit text;
  current_scope text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can manage fabric items.';
  end if;
  if length(trim(coalesce(requested_name, ''))) not between 1 and 120
     or length(trim(coalesce(requested_type, ''))) not between 1 and 120
     or length(coalesce(requested_color_name, '')) > 64
     or upper(coalesce(requested_color_hex, '')) !~ '^#[0-9A-F]{6}$'
     or requested_unit is null
     or requested_unit not in ('متر', 'توب') then
    raise exception 'Enter a valid fabric name, type, color, HEX value, and stock unit.';
  end if;

  if requested_fabric_id is null then
    insert into public.factory_fabrics (name, fabric_type, color_name, color_hex, unit)
    values (trim(requested_name), trim(requested_type),
            trim(coalesce(requested_color_name, '')), upper(requested_color_hex), requested_unit)
    returning id into saved_fabric_id;
  else
    select unit, stock_scope into current_unit, current_scope
    from public.factory_fabrics
    where id = requested_fabric_id
    for update;
    if not found then
      raise exception 'Fabric stock item not found.';
    end if;
    if current_unit is distinct from requested_unit and exists (
      select 1 from public.factory_fabric_transactions
      where fabric_id = requested_fabric_id
    ) then
      raise exception 'The stock unit cannot be changed after inventory transactions exist.';
    end if;
    update public.factory_fabrics
    set name = trim(requested_name),
        fabric_type = trim(requested_type),
        color_name = trim(coalesce(requested_color_name, '')),
        color_hex = upper(requested_color_hex),
        unit = requested_unit,
        updated_at = now()
    where id = requested_fabric_id;
    saved_fabric_id := requested_fabric_id;
  end if;
  return saved_fabric_id;
end;
$$;

revoke all on function public.save_factory_fabric(uuid, text, text, text, text, text) from public, anon, authenticated;

create or replace function public.record_factory_fabric_receipt(
  requested_fabric_id uuid,
  requested_quantity numeric,
  requested_received_at timestamptz,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_transaction_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record owner fabric inventory.';
  end if;
  if requested_fabric_id is null or requested_quantity is null
     or requested_quantity <= 0 or requested_quantity > 99999999999.999 then
    raise exception 'Select a fabric and enter a positive incoming quantity.';
  end if;

  update public.factory_fabrics
  set quantity_available = quantity_available + requested_quantity,
      updated_at = now()
  where id = requested_fabric_id
    and stock_scope = 'owner';
  if not found then
    raise exception 'Fabric stock item not found.';
  end if;

  insert into public.factory_fabric_transactions (
    fabric_id, transaction_type, quantity, notes, actor_id, created_at
  )
  values (
    requested_fabric_id, 'receipt', requested_quantity,
    coalesce(trim(requested_notes), ''), auth.uid(),
    coalesce(requested_received_at, now())
  )
  returning id into saved_transaction_id;
  return saved_transaction_id;
end;
$$;

revoke all on function public.record_factory_fabric_receipt(uuid, numeric, timestamptz, text) from public, anon, authenticated;

create or replace function public.record_factory_fabric_receipts(
  requested_items jsonb,
  requested_received_at timestamptz,
  requested_notes text
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  item jsonb;
  item_fabric_id uuid;
  item_quantity numeric;
  saved_count integer := 0;
  receipt_time timestamptz := coalesce(requested_received_at, now());
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record owner fabric inventory.';
  end if;
  if coalesce(jsonb_typeof(requested_items), '') <> 'array'
     or jsonb_array_length(requested_items) = 0 then
    raise exception 'Add at least one fabric receipt line.';
  end if;

  for item in select value from jsonb_array_elements(requested_items)
  loop
    item_fabric_id := nullif(item ->> 'fabricId', '')::uuid;
    item_quantity := nullif(item ->> 'quantity', '')::numeric;
    if item_fabric_id is null or item_quantity is null or item_quantity <= 0 then
      raise exception 'Each receipt line needs a stock item and a positive quantity.';
    end if;
    update public.factory_fabrics
    set quantity_available = quantity_available + item_quantity,
        updated_at = now()
    where id = item_fabric_id and stock_scope = 'owner';
    if not found then
      raise exception 'Owner fabric stock item % was not found.', item_fabric_id;
    end if;
    insert into public.factory_fabric_transactions (
      fabric_id, transaction_type, quantity, notes, actor_id, created_at
    )
    values (
      item_fabric_id, 'receipt', item_quantity,
      coalesce(trim(requested_notes), ''), auth.uid(), receipt_time
    );
    saved_count := saved_count + 1;
  end loop;
  return saved_count;
end;
$$;

revoke all on function public.record_factory_fabric_receipts(jsonb, timestamptz, text) from public, anon, authenticated;

drop function if exists public.register_factory_incoming_fabric(uuid, text, text, text, text, text, numeric, text, timestamptz, text);
create or replace function public.register_factory_incoming_fabric(
  requested_customer_id uuid,
  requested_name text,
  requested_color_name text,
  requested_color_hex text,
  requested_quantity numeric,
  requested_unit text,
  requested_received_at timestamptz,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_fabric_id uuid;
  receipt_time timestamptz := coalesce(requested_received_at, now());
begin
  if not public.has_active_factory_role(array['admin', 'cutting']) then
    raise exception 'Only active admins and cutting supervisors can register incoming fabric.';
  end if;
  if length(trim(coalesce(requested_name, ''))) not between 1 and 120
     or length(coalesce(requested_color_name, '')) > 64
     or upper(coalesce(requested_color_hex, '')) !~ '^#[0-9A-F]{6}$'
     or requested_quantity is null or requested_quantity <= 0
     or requested_quantity > 99999999999.999
     or requested_unit is null or requested_unit not in ('متر', 'توب')
     or (requested_unit = 'توب' and requested_quantity <> trunc(requested_quantity)) then
    raise exception 'Enter valid incoming fabric details and a positive quantity.';
  end if;
  if requested_customer_id is not null and not exists (
    select 1 from public.factory_clients where id = requested_customer_id
  ) then
    raise exception 'Selected client was not found.';
  end if;

  insert into public.factory_fabrics (
    stock_scope, customer_id, name, fabric_type, color_name, color_hex,
    unit, quantity_available, received_at, received_by
  )
  values (
    'incoming', requested_customer_id, trim(requested_name),
    trim(requested_name), trim(coalesce(requested_color_name, '')), upper(requested_color_hex),
    requested_unit, requested_quantity, receipt_time, auth.uid()
  )
  returning id into saved_fabric_id;

  insert into public.factory_fabric_transactions (
    fabric_id, transaction_type, quantity, notes, actor_id, created_at
  )
  values (
    saved_fabric_id, 'receipt', requested_quantity,
    coalesce(trim(requested_notes), ''), auth.uid(), receipt_time
  );
  return saved_fabric_id;
end;
$$;

revoke all on function public.register_factory_incoming_fabric(uuid, text, text, text, numeric, text, timestamptz, text) from public, anon, authenticated;

create or replace function public.register_factory_incoming_fabrics(
  requested_customer_id uuid,
  requested_items jsonb,
  requested_received_at timestamptz,
  requested_notes text
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  item jsonb;
  item_name text;
  item_color_name text;
  item_color_hex text;
  item_unit text;
  item_quantity numeric;
  saved_fabric_id uuid;
  saved_count integer := 0;
  receipt_time timestamptz := coalesce(requested_received_at, now());
begin
  if not public.has_active_factory_role(array['admin', 'cutting']) then
    raise exception 'Only active admins and cutting supervisors can register incoming fabric.';
  end if;
  if coalesce(jsonb_typeof(requested_items), '') <> 'array'
     or jsonb_array_length(requested_items) = 0 then
    raise exception 'Add at least one incoming fabric line.';
  end if;
  if requested_customer_id is not null and not exists (
    select 1 from public.factory_clients where id = requested_customer_id
  ) then
    raise exception 'Selected client was not found.';
  end if;

  for item in select value from jsonb_array_elements(requested_items)
  loop
    item_name := trim(coalesce(item ->> 'name', ''));
    item_color_name := trim(coalesce(item ->> 'colorName', ''));
    item_color_hex := upper(coalesce(nullif(item ->> 'colorHex', ''), '#FFFFFF'));
    item_unit := item ->> 'unit';
    item_quantity := nullif(item ->> 'quantity', '')::numeric;

    if length(item_name) not between 1 and 120
       or length(item_color_name) > 64
       or item_color_hex !~ '^#[0-9A-F]{6}$'
       or item_quantity is null or item_quantity <= 0 or item_quantity > 99999999999.999
       or item_unit not in ('متر', 'توب')
       or (item_unit = 'توب' and item_quantity <> trunc(item_quantity)) then
      raise exception 'Each incoming fabric line must include valid fabric, color, unit, and positive quantity details.';
    end if;

    perform pg_advisory_xact_lock(hashtextextended(
      concat_ws('|', coalesce(requested_customer_id::text, ''), lower(item_name), lower(item_color_name), item_color_hex, item_unit),
      0
    ));

    select id into saved_fabric_id
    from public.factory_fabrics
    where stock_scope = 'incoming'
      and customer_id is not distinct from requested_customer_id
      and lower(trim(name)) = lower(item_name)
      and lower(trim(fabric_type)) = lower(item_name)
      and lower(trim(color_name)) = lower(item_color_name)
      and color_hex = item_color_hex
      and unit = item_unit
    order by created_at, id
    limit 1
    for update;

    if found then
      update public.factory_fabrics
      set quantity_available = quantity_available + item_quantity,
          updated_at = now()
      where id = saved_fabric_id;
    else
      insert into public.factory_fabrics (
        stock_scope, customer_id, name, fabric_type, color_name, color_hex,
        unit, quantity_available, received_at, received_by
      )
      values (
        'incoming', requested_customer_id, item_name, item_name, item_color_name,
        item_color_hex, item_unit, item_quantity, receipt_time, auth.uid()
      )
      returning id into saved_fabric_id;
    end if;

    insert into public.factory_fabric_transactions (
      fabric_id, transaction_type, quantity, notes, actor_id, created_at
    )
    values (
      saved_fabric_id, 'receipt', item_quantity,
      coalesce(trim(requested_notes), ''), auth.uid(), receipt_time
    );
    saved_count := saved_count + 1;
  end loop;
  return saved_count;
end;
$$;

revoke all on function public.register_factory_incoming_fabrics(uuid, jsonb, timestamptz, text) from public, anon, authenticated;

create or replace function public.assign_factory_incoming_fabric(
  requested_fabric_id uuid,
  requested_customer_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can assign incoming fabric to a client.';
  end if;
  if requested_fabric_id is null then
    raise exception 'Select an incoming fabric record.';
  end if;
  if requested_customer_id is not null and not exists (
    select 1 from public.factory_clients where id = requested_customer_id
  ) then
    raise exception 'Selected client was not found.';
  end if;

  update public.factory_fabrics
  set customer_id = requested_customer_id,
      updated_at = now()
  where id = requested_fabric_id
    and stock_scope = 'incoming';
  if not found then
    raise exception 'Incoming fabric record was not found.';
  end if;
end;
$$;

revoke all on function public.assign_factory_incoming_fabric(uuid, uuid) from public, anon, authenticated;

create or replace function public.update_factory_fabric_inventory(
  requested_fabric_id uuid,
  requested_name text,
  requested_type text,
  requested_color_name text,
  requested_color_hex text,
  requested_unit text,
  requested_customer_id uuid,
  requested_quantity numeric
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_fabric public.factory_fabrics%rowtype;
  quantity_delta numeric;
  reserved_quantity numeric;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can edit fabric inventory.';
  end if;
  if requested_fabric_id is null
     or length(trim(coalesce(requested_name, ''))) not between 1 and 120
     or length(trim(coalesce(requested_type, ''))) not between 1 and 120
     or length(coalesce(requested_color_name, '')) > 64
     or upper(coalesce(requested_color_hex, '')) !~ '^#[0-9A-F]{6}$'
     or requested_unit is null
     or requested_unit not in ('متر', 'توب')
     or requested_quantity is null
     or requested_quantity < 0
     or requested_quantity > 99999999999.999
     or (requested_unit = 'توب' and requested_quantity <> trunc(requested_quantity)) then
    raise exception 'Enter valid fabric details and a non-negative stock quantity.';
  end if;
  if requested_customer_id is not null and not exists (
    select 1 from public.factory_clients where id = requested_customer_id
  ) then
    raise exception 'Selected client was not found.';
  end if;

  select *
    into current_fabric
  from public.factory_fabrics
  where id = requested_fabric_id
  for update;
  if not found then
    raise exception 'Fabric stock item not found.';
  end if;
  if current_fabric.stock_scope = 'owner' and requested_customer_id is not null then
    raise exception 'Owner fabric stock cannot be assigned to a client.';
  end if;
  if current_fabric.unit is distinct from requested_unit and exists (
    select 1 from public.factory_fabric_transactions
    where fabric_id = requested_fabric_id
  ) then
    raise exception 'The stock unit cannot be changed after inventory transactions exist.';
  end if;
  select coalesce(sum(quantity), 0)
    into reserved_quantity
  from public.factory_cutting_request_reservations
  where fabric_id = requested_fabric_id;
  if requested_quantity < reserved_quantity then
    raise exception 'The stock quantity cannot be lower than fabric already reserved for cutting.';
  end if;
  if current_fabric.customer_id is distinct from requested_customer_id
     and reserved_quantity > 0 then
    raise exception 'A fabric assigned to an active cutting request cannot be reassigned.';
  end if;

  quantity_delta := requested_quantity - current_fabric.quantity_available;
  update public.factory_fabrics
  set name = trim(requested_name),
      fabric_type = trim(requested_type),
      color_name = trim(coalesce(requested_color_name, '')),
      color_hex = upper(requested_color_hex),
      unit = requested_unit,
      customer_id = case when stock_scope = 'incoming' then requested_customer_id else null end,
      quantity_available = requested_quantity,
      updated_at = now()
  where id = requested_fabric_id;

  if quantity_delta <> 0 then
    insert into public.factory_fabric_transactions (
      fabric_id, transaction_type, quantity, notes, actor_id, created_at
    )
    values (
      requested_fabric_id,
      case when quantity_delta > 0 then 'adjustment_in' else 'adjustment_out' end,
      abs(quantity_delta),
      'تعديل رصيد القماش من نافذة المخزن',
      auth.uid(),
      now()
    );
  end if;
end;
$$;

revoke all on function public.update_factory_fabric_inventory(uuid, text, text, text, text, text, uuid, numeric) from public, anon, authenticated;

create or replace function public.adjust_factory_fabric_stock(
  requested_fabric_id uuid,
  requested_adjustment numeric,
  requested_adjusted_at timestamptz,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  saved_transaction_id uuid;
  adjustment_type text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can adjust fabric stock.';
  end if;
  if requested_fabric_id is null or requested_adjustment is null
     or requested_adjustment = 0
     or abs(requested_adjustment) > 99999999999.999 then
    raise exception 'Select a fabric and enter a non-zero stock adjustment.';
  end if;

  update public.factory_fabrics
  set quantity_available = quantity_available + requested_adjustment,
      updated_at = now()
  where id = requested_fabric_id
    and stock_scope = 'owner'
    and quantity_available + requested_adjustment >= 0;
  if not found then
    raise exception 'Fabric item not found or the adjustment would make stock negative.';
  end if;

  adjustment_type := case when requested_adjustment > 0 then 'adjustment_in' else 'adjustment_out' end;
  insert into public.factory_fabric_transactions (
    fabric_id, transaction_type, quantity, notes, actor_id, created_at
  )
  values (
    requested_fabric_id, adjustment_type, abs(requested_adjustment),
    coalesce(trim(requested_notes), ''), auth.uid(),
    coalesce(requested_adjusted_at, now())
  )
  returning id into saved_transaction_id;
  return saved_transaction_id;
end;
$$;

revoke all on function public.adjust_factory_fabric_stock(uuid, numeric, timestamptz, text) from public, anon, authenticated;

create or replace function public.record_factory_fabric_withdrawal(
  requested_fabric_id uuid,
  requested_quantity numeric,
  requested_occurred_at timestamptz,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
begin
  raise exception 'Fabric outflow must be recorded through a cutting order.';
end;
$$;

revoke all on function public.record_factory_fabric_withdrawal(uuid, numeric, timestamptz, text) from public, anon, authenticated;

create or replace function public.delete_factory_fabric(requested_fabric_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete fabric stock items.';
  end if;
  if requested_fabric_id is null then
    raise exception 'A valid fabric stock item is required.';
  end if;
  perform 1
  from public.factory_fabrics
  where id = requested_fabric_id
  for update;
  if not found then
    raise exception 'Fabric stock item not found.';
  end if;
  if exists (
    select 1
    from public.factory_fabric_transactions
    where fabric_id = requested_fabric_id
      and order_id is not null
  ) then
    raise exception 'Fabric used by a cutting order cannot be deleted; preserve its stock history.';
  end if;
  if exists (
    select 1
    from public.production_stages
    where fabric_id = requested_fabric_id
  ) then
    raise exception 'Fabric referenced by a production stage cannot be deleted; preserve its production history.';
  end if;
  if exists (
    select 1
    from public.factory_cutting_request_reservations
    where fabric_id = requested_fabric_id
  ) then
    raise exception 'Fabric reserved by an active cutting request cannot be deleted.';
  end if;

  delete from public.factory_fabric_transactions
  where fabric_id = requested_fabric_id;
  delete from public.factory_fabrics
  where id = requested_fabric_id;
end;
$$;

revoke all on function public.delete_factory_fabric(uuid) from public, anon, authenticated;

drop function if exists public.reconcile_factory_fabric_usage(uuid, uuid, numeric);
create or replace function public.reconcile_factory_fabric_usage(
  requested_order_id uuid,
  requested_fabric_id uuid,
  requested_quantity numeric,
  requested_external_source text
)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  prior_fabric_id uuid;
  prior_quantity numeric(14, 3);
  resolved_fabric public.factory_fabrics%rowtype;
  quantity_delta numeric(14, 3);
  order_customer_id uuid;
  reserved_quantity numeric(14, 3);
begin
  if requested_order_id is null
     or requested_quantity is null or requested_quantity <= 0
     or requested_quantity > 99999999999.999 then
    raise exception 'Select fabric stock or identify an external source and enter a positive amount.';
  end if;

  select fabric_id, fabric_quantity
    into prior_fabric_id, prior_quantity
  from public.production_stages
  where order_id = requested_order_id and stage_name = 'cutting'
  for update;
  if not found then
    raise exception 'The cutting stage for this order does not exist.';
  end if;

  prior_quantity := coalesce(prior_quantity, 0);
  if requested_fabric_id is null then
    if length(trim(coalesce(requested_external_source, ''))) not between 1 and 120 then
      raise exception 'Name the external fabric source.';
    end if;
    if prior_fabric_id is not null and prior_quantity > 0 then
      update public.factory_fabrics
      set quantity_available = quantity_available + prior_quantity,
          updated_at = now()
      where id = prior_fabric_id;
      insert into public.factory_fabric_transactions (
        fabric_id, order_id, transaction_type, quantity, notes, actor_id
      )
      values (prior_fabric_id, requested_order_id, 'return', prior_quantity,
              'إرجاع قماش المخزن عند استخدام خامة خارجية', auth.uid());
    end if;
    return trim(requested_external_source);
  end if;

  select * into resolved_fabric
  from public.factory_fabrics
  where id = requested_fabric_id
  for update;
  if not found then
    raise exception 'Selected fabric stock item not found.';
  end if;
  if resolved_fabric.stock_scope <> 'incoming' then
    raise exception 'Cutting may only use fabric registered as incoming for cutting.';
  end if;
  if resolved_fabric.unit not in ('متر', 'توب') then
    raise exception 'The selected stock item has an unsupported measurement unit.';
  end if;
  if resolved_fabric.unit = 'توب' and requested_quantity <> trunc(requested_quantity) then
    raise exception 'Fabric withdrawn from stock must use a whole number of توب.';
  end if;

  select customer_id into order_customer_id
  from public.orders
  where id = requested_order_id;
  if resolved_fabric.customer_id is null then
    raise exception 'Assign incoming fabric to a client before using it for cutting.';
  end if;
  if resolved_fabric.customer_id is distinct from order_customer_id then
    raise exception 'Incoming fabric is assigned to a different client.';
  end if;

  if prior_fabric_id = requested_fabric_id then
    quantity_delta := requested_quantity - prior_quantity;
    if quantity_delta > 0 then
      select coalesce(sum(quantity), 0)
        into reserved_quantity
      from public.factory_cutting_request_reservations
      where fabric_id = requested_fabric_id;
      if resolved_fabric.quantity_available - reserved_quantity < quantity_delta then
        raise exception 'Not enough unreserved fabric remains in stock for this withdrawal.';
      end if;
      update public.factory_fabrics
      set quantity_available = quantity_available - quantity_delta,
          updated_at = now()
      where id = requested_fabric_id and quantity_available >= quantity_delta;
      if not found then
        raise exception 'Not enough fabric remains in stock for this withdrawal.';
      end if;
      insert into public.factory_fabric_transactions (
        fabric_id, order_id, transaction_type, quantity, notes, actor_id
      )
      values (requested_fabric_id, requested_order_id, 'withdrawal', quantity_delta,
              'سحب قماش لطلب القص', auth.uid());
    elsif quantity_delta < 0 then
      update public.factory_fabrics
      set quantity_available = quantity_available + abs(quantity_delta),
          updated_at = now()
      where id = requested_fabric_id;
      insert into public.factory_fabric_transactions (
        fabric_id, order_id, transaction_type, quantity, notes, actor_id
      )
      values (requested_fabric_id, requested_order_id, 'return', abs(quantity_delta),
              'تسوية كمية قماش مستخدمة لطلب القص', auth.uid());
    end if;
  else
    if prior_fabric_id is not null and prior_quantity > 0 then
      select coalesce(sum(quantity), 0)
        into reserved_quantity
      from public.factory_cutting_request_reservations
      where fabric_id = requested_fabric_id;
      if resolved_fabric.quantity_available - reserved_quantity < requested_quantity then
        raise exception 'Not enough unreserved fabric remains in stock for this withdrawal.';
      end if;
      update public.factory_fabrics
      set quantity_available = quantity_available + prior_quantity,
          updated_at = now()
      where id = prior_fabric_id;
      insert into public.factory_fabric_transactions (
        fabric_id, order_id, transaction_type, quantity, notes, actor_id
      )
      values (prior_fabric_id, requested_order_id, 'return', prior_quantity,
              'إرجاع قماش عند تغيير خامة طلب القص', auth.uid());
    end if;
    update public.factory_fabrics
    set quantity_available = quantity_available - requested_quantity,
        updated_at = now()
    where id = requested_fabric_id and quantity_available >= requested_quantity;
    if not found then
      raise exception 'Not enough fabric remains in stock for this withdrawal.';
    end if;
    insert into public.factory_fabric_transactions (
      fabric_id, order_id, transaction_type, quantity, notes, actor_id
    )
    values (requested_fabric_id, requested_order_id, 'withdrawal', requested_quantity,
            'سحب قماش لطلب القص', auth.uid());
  end if;
  return resolved_fabric.name;
end;
$$;

revoke all on function public.reconcile_factory_fabric_usage(uuid, uuid, numeric, text) from public, anon, authenticated;

create or replace function public.reconcile_factory_cutting_fabric_lines(
  requested_order_id uuid,
  requested_fabric_lines jsonb
)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  cutting_stage public.production_stages%rowtype;
  line record;
  stock public.factory_fabrics%rowtype;
  order_customer_id uuid;
  fabric_key uuid;
  previous_quantity numeric(14, 3);
  requested_quantity numeric(14, 3);
  quantity_delta numeric(14, 3);
  reserved_quantity numeric(14, 3);
  resolved_name text;
begin
  if requested_order_id is null
     or coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
     or jsonb_array_length(requested_fabric_lines) not between 1 and 100 then
    raise exception 'Select between 1 and 100 valid fabric lines for this cutting bed.';
  end if;

  select customer_id into order_customer_id
  from public.orders
  where id = requested_order_id
  for update;
  if not found then
    raise exception 'The factory order for this cutting bed does not exist.';
  end if;

  select * into cutting_stage
  from public.production_stages
  where order_id = requested_order_id and stage_name = 'cutting'
  for update;
  if not found then
    raise exception 'The cutting stage for this order does not exist.';
  end if;

  for line in
    select item.fabric_id, item.name, item.fabric_type, item.color_name,
           item.color_hex, item.quantity, item.unit, item.source
    from jsonb_to_recordset(requested_fabric_lines) as item(
      fabric_id uuid, name text, fabric_type text, color_name text,
      color_hex text, quantity numeric, unit text, source text
    )
  loop
    if line.quantity is null or line.quantity <= 0 or line.quantity > 99999999999.999
       or line.unit is null or line.unit not in ('متر', 'توب')
       or (line.unit = 'متر' and line.quantity * 1000 <> trunc(line.quantity * 1000))
       or (line.unit = 'توب' and line.quantity <> trunc(line.quantity))
       or length(trim(coalesce(line.name, ''))) not between 1 and 120
       or length(trim(coalesce(line.color_name, ''))) > 64
       or (line.color_hex is not null and line.color_hex !~ '^#[0-9A-Fa-f]{6}$') then
      raise exception 'Each cutting fabric line must have a valid name, color, unit, and quantity.';
    end if;

    if line.fabric_id is null then
      if length(trim(coalesce(line.source, ''))) not between 1 and 120 then
        raise exception 'Name the external fabric source for every unregistered fabric line.';
      end if;
    else
      select * into stock
      from public.factory_fabrics
      where id = line.fabric_id;
      if not found or stock.stock_scope <> 'incoming'
         or stock.customer_id is distinct from order_customer_id
         or stock.unit is distinct from line.unit
         or stock.name is distinct from line.name
         or stock.fabric_type is distinct from coalesce(line.fabric_type, '')
         or stock.color_name is distinct from coalesce(line.color_name, '')
         or stock.color_hex is distinct from coalesce(line.color_hex, stock.color_hex) then
        raise exception 'Every selected stock fabric must belong to this order customer and use its registered unit.';
      end if;
    end if;
  end loop;

  for fabric_key in
    select distinct ids.fabric_id
    from (
      select (item ->> 'fabric_id')::uuid as fabric_id
      from jsonb_array_elements(coalesce(cutting_stage.fabric_lines, '[]'::jsonb)) as item
      where coalesce(item ->> 'fabric_id', '') <> ''
      union
      select cutting_stage.fabric_id
      where cutting_stage.fabric_id is not null
        and jsonb_array_length(coalesce(cutting_stage.fabric_lines, '[]'::jsonb)) = 0
      union
      select (item ->> 'fabric_id')::uuid as fabric_id
      from jsonb_array_elements(requested_fabric_lines) as item
      where coalesce(item ->> 'fabric_id', '') <> ''
    ) as ids
    order by ids.fabric_id
  loop
    select * into stock
    from public.factory_fabrics
    where id = fabric_key
    for update;
    if not found then
      raise exception 'A fabric stock item used by this cutting bed no longer exists.';
    end if;
    if stock.stock_scope <> 'incoming'
       or stock.customer_id is distinct from order_customer_id
       or exists (
         select 1
         from jsonb_array_elements(requested_fabric_lines) as item
         where (item ->> 'fabric_id')::uuid = fabric_key
           and (
             stock.unit is distinct from (item ->> 'unit')
             or stock.name is distinct from (item ->> 'name')
             or stock.fabric_type is distinct from coalesce(item ->> 'fabric_type', '')
             or stock.color_name is distinct from coalesce(item ->> 'color_name', '')
             or stock.color_hex is distinct from coalesce((item ->> 'color_hex'), stock.color_hex)
           )
       ) then
      raise exception 'Every selected stock fabric must belong to this order customer and use its registered details.';
    end if;

    select coalesce(sum((item ->> 'quantity')::numeric), 0)
      into requested_quantity
    from jsonb_array_elements(requested_fabric_lines) as item
    where (item ->> 'fabric_id')::uuid = fabric_key;

    if jsonb_array_length(coalesce(cutting_stage.fabric_lines, '[]'::jsonb)) > 0 then
      select coalesce(sum((item ->> 'quantity')::numeric), 0)
        into previous_quantity
      from jsonb_array_elements(cutting_stage.fabric_lines) as item
      where (item ->> 'fabric_id')::uuid = fabric_key;
    else
      previous_quantity := case when cutting_stage.fabric_id = fabric_key
        then cutting_stage.fabric_quantity else 0 end;
    end if;

    quantity_delta := requested_quantity - coalesce(previous_quantity, 0);
    if quantity_delta > 0 then
      select coalesce(sum(quantity), 0)
        into reserved_quantity
      from public.factory_cutting_request_reservations
      where fabric_id = fabric_key;
      if stock.quantity_available - reserved_quantity < quantity_delta then
        raise exception 'Not enough unreserved fabric remains in stock for this withdrawal.';
      end if;
      update public.factory_fabrics
      set quantity_available = quantity_available - quantity_delta,
          updated_at = now()
      where id = fabric_key and quantity_available >= quantity_delta;
      if not found then
        raise exception 'Not enough fabric remains in stock for this withdrawal.';
      end if;
      insert into public.factory_fabric_transactions (
        fabric_id, order_id, transaction_type, quantity, notes, actor_id
      )
      values (fabric_key, requested_order_id, 'withdrawal', quantity_delta,
              'سحب قماش لفرشة القص', auth.uid());
    elsif quantity_delta < 0 then
      update public.factory_fabrics
      set quantity_available = quantity_available + abs(quantity_delta),
          updated_at = now()
      where id = fabric_key;
      insert into public.factory_fabric_transactions (
        fabric_id, order_id, transaction_type, quantity, notes, actor_id
      )
      values (fabric_key, requested_order_id, 'return', abs(quantity_delta),
              'تسوية كمية قماش مستخدمة لفرشة القص', auth.uid());
    end if;
  end loop;

  select string_agg(distinct concat_ws(' ', trim(item ->> 'name'),
    nullif(trim(item ->> 'color_name'), '')), '، ')
    into resolved_name
  from jsonb_array_elements(requested_fabric_lines) as item;

  return coalesce(nullif(resolved_name, ''), 'قماش مسجل');
end;
$$;

revoke all on function public.reconcile_factory_cutting_fabric_lines(uuid, jsonb) from public, anon, authenticated;

create index if not exists factory_deliveries_customer_date_idx
  on public.factory_deliveries (customer_id, delivered_at desc);
create index if not exists factory_deliveries_order_date_idx
  on public.factory_deliveries (order_id, delivered_at desc);
create unique index if not exists factory_deliveries_legacy_order_idx
  on public.factory_deliveries (order_id)
  where legacy_import;

insert into public.factory_deliveries (
  order_id, customer_id, quantity, price_per_piece, expected_delivery_date, delivered_at, legacy_import
)
select factory_order.id,
       factory_order.customer_id,
       factory_order.delivered_pieces,
       factory_order.price_per_piece,
       factory_order.expected_delivery_date,
       factory_order.created_at,
       true
from public.orders as factory_order
where factory_order.customer_id is not null
  and factory_order.delivered_pieces > 0
on conflict (order_id) where legacy_import do nothing;

update public.factory_deliveries as delivery
set expected_delivery_date = factory_order.expected_delivery_date
from public.orders as factory_order
where delivery.order_id = factory_order.id
  and delivery.expected_delivery_date is null;

update public.orders as factory_order
set status = 'جاهز للتسليم'
where factory_order.status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
  and factory_order.total_pieces > 0
  and greatest(
    factory_order.delivered_pieces,
    coalesce((
      select sum(delivery.quantity)::integer
      from public.factory_deliveries as delivery
      where delivery.order_id = factory_order.id
    ), 0)
  ) < factory_order.total_pieces;

drop function if exists public.record_factory_delivery(uuid, integer);
create or replace function public.record_factory_delivery(
  requested_order_id uuid,
  requested_quantity integer,
  requested_recipient_name text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_customer_id uuid;
  current_order public.orders%rowtype;
  saved_delivery_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record factory deliveries.';
  end if;
  if requested_order_id is null or requested_quantity is null or requested_quantity <= 0
     or length(trim(coalesce(requested_recipient_name, ''))) = 0 then
    raise exception 'A valid order, positive delivery quantity, and recipient name are required.';
  end if;

  select customer_id
    into matched_customer_id
  from public.orders
  where id = requested_order_id;
  if not found or matched_customer_id is null then
    raise exception 'Factory order not found or has no customer.';
  end if;

  perform 1
  from public.factory_clients
  where id = matched_customer_id
  for update;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.customer_id <> matched_customer_id then
    raise exception 'Factory order changed while the delivery was being recorded.';
  end if;
  if current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق') then
    raise exception 'Closed or archived factory orders cannot receive new deliveries.';
  end if;
  if current_order.total_pieces <= 0 then
    raise exception 'Record the actual cut quantity before recording a delivery.';
  end if;
  insert into public.factory_deliveries (
    order_id, customer_id, quantity, price_per_piece, recipient_name, expected_delivery_date
  )
  values (
    current_order.id, current_order.customer_id, requested_quantity, current_order.price_per_piece,
    trim(requested_recipient_name), current_order.expected_delivery_date
  )
  returning id into saved_delivery_id;

  update public.orders
  set delivered_pieces = delivered_pieces + requested_quantity,
      status = case
        when status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
          and delivered_pieces < total_pieces
          then 'جاهز للتسليم'
        else status
      end
  where id = current_order.id;

  update public.production_stages
  set target_quantity = greatest(target_quantity, current_order.delivered_pieces + requested_quantity),
      completed_quantity = current_order.delivered_pieces + requested_quantity,
      updated_at = now()
  where order_id = current_order.id
    and stage_name = 'delivery';

  return saved_delivery_id;
end;
$$;

create or replace function public.record_factory_delivery_with_distribution(
  requested_order_id uuid,
  requested_quantity integer,
  requested_recipient_name text,
  requested_color_size_data jsonb
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  requested_cell record;
  original_cell_quantity integer;
  previously_delivered_quantity numeric;
  saved_delivery_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record factory deliveries.';
  end if;
  if requested_order_id is null
     or requested_quantity is null
     or requested_quantity <= 0
     or length(trim(coalesce(requested_recipient_name, ''))) = 0
     or not public.factory_production_colors_match_quantity(requested_color_size_data, requested_quantity) then
    raise exception 'A valid order, positive delivery quantity, recipient, and matching color/size allocation are required.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.customer_id is null then
    raise exception 'Factory order not found or has no customer.';
  end if;
  if current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
     or current_order.total_pieces <= 0 then
    raise exception 'The order is closed, archived, or uncut.';
  end if;
  if coalesce((
    select sum(delivery.quantity)
    from public.factory_deliveries as delivery
    where delivery.order_id = requested_order_id
  ), 0) <> current_order.delivered_pieces then
    raise exception 'The recorded order delivery total does not match its official delivery ledger; reconcile it before detailed delivery.';
  end if;
  if exists (
    select 1
    from public.factory_deliveries as delivery
    where delivery.order_id = requested_order_id
      and (
        delivery.legacy_import
        or not public.factory_production_colors_match_quantity(delivery.color_size_data, delivery.quantity)
      )
  ) then
    raise exception 'An earlier delivery has no verified color/size allocation; review it before recording a detailed delivery.';
  end if;

  perform 1 from public.factory_clients where id = current_order.customer_id for update;
  insert into public.factory_deliveries (
    order_id, customer_id, quantity, price_per_piece, recipient_name,
    expected_delivery_date, color_size_data
  )
  values (
    current_order.id, current_order.customer_id, requested_quantity,
    current_order.price_per_piece, trim(requested_recipient_name),
    current_order.expected_delivery_date, requested_color_size_data
  )
  returning id into saved_delivery_id;

  update public.orders
  set delivered_pieces = delivered_pieces + requested_quantity
  where id = current_order.id;
  update public.production_stages
  set target_quantity = greatest(target_quantity, current_order.delivered_pieces + requested_quantity),
      completed_quantity = current_order.delivered_pieces + requested_quantity,
      updated_at = now()
  where order_id = current_order.id and stage_name = 'delivery';
  return saved_delivery_id;
end;
$$;

drop function if exists public.complete_factory_handover(uuid, integer, text);
create function public.complete_factory_handover(
  requested_order_id uuid,
  requested_final_batch_qty integer,
  requested_recipient_name text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  matched_customer_id uuid;
  final_delivered_quantity integer;
  has_prior_deliveries boolean;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can complete factory handovers.';
  end if;
  if requested_order_id is null
     or requested_final_batch_qty is null
     or requested_final_batch_qty < 0 then
    raise exception 'A valid order and nonnegative final delivery batch quantity are required.';
  end if;

  select customer_id
    into matched_customer_id
  from public.orders
  where id = requested_order_id;
  if not found or matched_customer_id is null then
    raise exception 'Factory order not found or has no customer.';
  end if;

  perform 1
  from public.factory_clients
  where id = matched_customer_id
  for update;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.customer_id is distinct from matched_customer_id then
    raise exception 'Factory order changed while the handover was being completed.';
  end if;
  if current_order.archived_at is not null
     or current_order.workflow_archived_at is not null then
    raise exception 'Closed or archived factory orders cannot be completed again.';
  end if;
  if current_order.status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق') then
    raise exception 'Closed factory orders cannot be completed again.';
  end if;
  if current_order.total_pieces <= 0 then
    raise exception 'Record the actual cut quantity before completing the handover.';
  end if;
  select current_order.delivered_pieces > 0 or exists (
    select 1 from public.factory_deliveries
    where order_id = current_order.id
  ) into has_prior_deliveries;
  if not has_prior_deliveries
     and requested_final_batch_qty < 1 then
    raise exception 'The first handover must record at least one delivered piece.';
  end if;
  final_delivered_quantity := current_order.delivered_pieces + requested_final_batch_qty;
  if requested_final_batch_qty > 0 then
    if length(trim(coalesce(requested_recipient_name, ''))) = 0 then
      raise exception 'A recipient name is required when recording an additional delivery.';
    end if;

    insert into public.factory_deliveries (
      order_id, customer_id, quantity, price_per_piece, recipient_name, expected_delivery_date
    )
    values (
      current_order.id, current_order.customer_id, requested_final_batch_qty,
      current_order.price_per_piece, trim(requested_recipient_name),
      current_order.expected_delivery_date
    );
  end if;

  update public.orders
  set original_total_pieces = case
        when original_total_pieces = 0 then current_order.total_pieces
        else original_total_pieces
      end,
      delivered_pieces = final_delivered_quantity,
      status = 'تم التسليم'
  where id = current_order.id;

  update public.production_stages
  set target_quantity = final_delivered_quantity,
      completed_quantity = final_delivered_quantity,
      status = 'مكتمل',
      updated_at = now()
  where order_id = current_order.id
    and stage_name = 'delivery';
end;
$$;

create or replace function public.admin_update_factory_delivery_quantity(
  requested_order_id uuid,
  requested_delivery_id uuid,
  requested_quantity integer
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  current_delivery public.factory_deliveries%rowtype;
  updated_delivered_quantity integer;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can adjust factory delivery quantities.';
  end if;
  if requested_order_id is null or requested_delivery_id is null
     or requested_quantity is null or requested_quantity < 0 then
    raise exception 'A valid order, delivery, and nonnegative quantity are required.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found then
    raise exception 'Factory order not found.';
  end if;
  if current_order.archived_at is not null then
    raise exception 'Archived factory deliveries cannot be adjusted.';
  end if;

  select *
    into current_delivery
  from public.factory_deliveries
  where id = requested_delivery_id
    and order_id = requested_order_id
  for update;
  if not found then
    raise exception 'The delivery does not belong to this factory order.';
  end if;

  if requested_quantity = 0 then
    delete from public.factory_deliveries
    where id = requested_delivery_id
      and order_id = requested_order_id;
  else
    update public.factory_deliveries
    set quantity = requested_quantity,
        color_size_data = case
          when public.factory_production_colors_match_quantity(current_delivery.color_size_data, requested_quantity)
            then current_delivery.color_size_data
          else '[]'::jsonb
        end
    where id = requested_delivery_id
      and order_id = requested_order_id;
  end if;

  select coalesce(sum(quantity), 0)::integer
    into updated_delivered_quantity
  from public.factory_deliveries
  where order_id = requested_order_id;

  update public.orders
  set delivered_pieces = updated_delivered_quantity,
      status = case
        when status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
          and updated_delivered_quantity < total_pieces
          then 'جاهز للتسليم'
        else status
      end
  where id = requested_order_id;

  update public.production_stages
  set target_quantity = greatest(target_quantity, updated_delivered_quantity),
      completed_quantity = updated_delivered_quantity,
      status = case when updated_delivered_quantity = 0 then 'قيد الانتظار' else status end,
      updated_at = now()
  where order_id = requested_order_id
    and stage_name = 'delivery';

  return updated_delivered_quantity;
end;
$$;

create or replace function public.calculate_factory_cutting_breakdown(
  requested_size_data jsonb,
  requested_color_ply_data jsonb
)
returns table (normalized_sizes jsonb, normalized_colors text, total_pieces integer, total_plys integer)
language plpgsql
immutable
set search_path = public
as $$
declare
  size_type text;
  size_name text;
  selected_sizes text[] := array[]::text[];
  normalized_size_order text[] := array[]::text[];
  selected_colors text[] := array[]::text[];
  expected_counts jsonb := '{}'::jsonb;
  expected_multiplicities jsonb := '{}'::jsonb;
  color_entry jsonb;
  raw_plys text;
  color_name text;
  color_plys numeric;
  plys_sum numeric := 0;
  calculated_total numeric;
begin
  if coalesce(jsonb_typeof(requested_size_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'sizes'), '') <> 'array'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'colors'), '') <> 'array' then
    raise exception 'Cutting progress must contain valid size and color arrays.';
  end if;

  size_type := requested_color_ply_data ->> 'type';
  if jsonb_array_length(requested_color_ply_data -> 'sizes') > 0
     and coalesce(size_type, '') not in ('men', 'women', 'children') then
    raise exception 'Select a supported size category.';
  end if;

  for size_name in
    select selected_size.name
    from jsonb_array_elements_text(requested_color_ply_data -> 'sizes')
      with ordinality as selected_size(name, position)
    order by selected_size.position
  loop
    if coalesce(size_type, '') not in ('men', 'women', 'children') then
      raise exception 'Select a supported size category before selecting sizes.';
    end if;
    if (size_type in ('men', 'women') and size_name not in ('XS', 'SX', 'S', 'M', 'L', 'XL', '2XL', '3XL', '4XL'))
       or (size_type = 'children' and size_name !~ '^([1-9]|1[0-9]|2[0-9])$')
       then
      raise exception 'The selected size list contains an invalid size.';
    end if;
    selected_sizes := array_append(selected_sizes, case when size_name = 'SX' then 'XS' else size_name end);
  end loop;
  for color_entry in
    select value from jsonb_array_elements(requested_color_ply_data -> 'colors')
  loop
    color_name := upper(trim(coalesce(color_entry ->> 'color', '')));
    raw_plys := trim(coalesce(color_entry ->> 'plys', ''));
    if color_name !~ '^#[0-9A-F]{6}$'
       or raw_plys !~ '^[0-9]+$'
       or length(trim(coalesce(color_entry ->> 'name', ''))) = 0
       or length(trim(coalesce(color_entry ->> 'name', ''))) > 64 then
      raise exception 'Each color must have a name, a valid HEX value, and a positive integer ply count.';
    end if;
    color_plys := raw_plys::numeric;
    if color_plys < 1 or color_plys > 2147483647
       or color_name = any(selected_colors) then
      raise exception 'Color ply counts must be positive, within range, and colors must be unique.';
    end if;
    plys_sum := plys_sum + color_plys;
    if plys_sum > 2147483647 then
      raise exception 'The total number of color plys exceeds the supported quantity.';
    end if;
    selected_colors := array_append(selected_colors, color_name);
  end loop;
  calculated_total := case
    when cardinality(selected_colors) = 0 or cardinality(selected_sizes) = 0 then 0
    else plys_sum * cardinality(selected_sizes)
  end;
  if calculated_total < 0 or calculated_total > 2147483647 then
    raise exception 'The calculated cutting quantity exceeds the supported range.';
  end if;
  foreach size_name in array selected_sizes loop
    normalized_size_order := array_append(normalized_size_order, size_name);
    expected_counts := expected_counts || jsonb_build_object(
      size_name,
      (coalesce(nullif(expected_counts ->> size_name, '')::numeric, 0) + plys_sum)::integer::text
    );
    expected_multiplicities := expected_multiplicities || jsonb_build_object(
      size_name,
      coalesce(nullif(expected_multiplicities ->> size_name, '')::integer, 0) + 1
    );
  end loop;
  normalized_sizes := jsonb_build_object(
    'type', size_type,
    'counts', expected_counts,
    'multiplicities', expected_multiplicities,
    'sizes', to_jsonb(normalized_size_order)
  );
  if cardinality(selected_colors) > 0
     and cardinality(selected_sizes) > 0
     and requested_size_data is distinct from normalized_sizes then
    raise exception 'The supplied size quantities do not match the selected sizes and color ply counts.';
  end if;
  normalized_colors := array_to_string(selected_colors, ', ');
  total_pieces := calculated_total::integer;
  total_plys := plys_sum::integer;
  return next;
end;
$$;

drop function if exists public.submit_factory_cutting(uuid, text, text, jsonb, text, text, text, integer, integer, text);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, text, text, text, integer, integer, text);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, integer, text);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, integer, text, uuid, numeric);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, integer, text, uuid, numeric, text);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text, uuid);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text, uuid, uuid);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text, uuid, uuid, uuid);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text, uuid, uuid, uuid, jsonb);
drop function if exists public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text, uuid, uuid, uuid, jsonb, text, boolean);
drop function if exists public.read_factory_cutting_clients();
create function public.read_factory_cutting_clients()
returns table (id uuid, name text, brand_name text)
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.has_active_factory_role(array['cutting']) then
    raise exception 'Only active cutting supervisors can read the client list.';
  end if;

  return query
    select customer.id, customer.name, customer.brand_name
    from public.factory_clients as customer
    order by customer.name;
end;
$$;

create function public.submit_factory_cutting(
  requested_order_id uuid,
  requested_customer_id uuid,
  requested_model_name text,
  requested_model_number text,
  requested_size_data jsonb,
  requested_color_ply_data jsonb,
  requested_model_image_url text,
  requested_fabric text,
  requested_fabric_details text,
  requested_bolt_count integer,
  requested_technical_notes text,
  requested_fabric_id uuid,
  requested_fabric_quantity numeric,
  requested_external_fabric_unit text,
  requested_source_order_id uuid,
  requested_cutting_request_id uuid,
  requested_catalog_model_id uuid,
  requested_fabric_lines jsonb,
  requested_set_component text default 'whole',
  requested_separate_set_group boolean default false
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_customer public.factory_clients%rowtype;
  source_model public.orders%rowtype;
  catalog_model public.factory_model_catalog%rowtype;
  cutting_request public.factory_cutting_requests%rowtype;
  selected_fabric public.factory_fabrics%rowtype;
  submitted_by_name text;
  normalized_sizes jsonb;
  normalized_colors text;
  cut_total integer;
  total_plys integer;
  fabric_unit text;
  fabric_line jsonb;
  first_fabric_line jsonb;
  first_fabric_id uuid;
  first_fabric_quantity numeric(14, 3);
  first_bolt_count integer := 0;
  combined_fabric_label text;
  line_quantity numeric(14, 3);
  saved_fabric_lines jsonb;
  component_cutting_data jsonb := '{}'::jsonb;
begin
  if not (
    public.is_active_factory_admin()
    or public.has_active_factory_role(array['cutting'])
  ) then
    raise exception 'Only active admins or cutting supervisors can submit new cutting orders.';
  end if;
  if requested_order_id is null
     or requested_customer_id is null
     or (length(trim(coalesce(requested_model_name, ''))) = 0
         and length(trim(coalesce(requested_model_number, ''))) = 0)
     or requested_size_data is null
     or coalesce(jsonb_typeof(requested_size_data), '') <> 'object'
     or requested_color_ply_data is null
     or coalesce(jsonb_typeof(requested_color_ply_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'colors'), '') <> 'array'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'sizes'), '') <> 'array'
     or coalesce(requested_color_ply_data ->> 'type', '') not in ('men', 'women', 'children')
     or length(trim(coalesce(requested_fabric_details, ''))) > 240
     or length(trim(coalesce(requested_technical_notes, ''))) > 2000
     or coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
     or jsonb_array_length(coalesce(requested_fabric_lines, '[]'::jsonb)) = 0
     or jsonb_array_length(coalesce(requested_fabric_lines, '[]'::jsonb)) > 100 then
    raise exception 'A valid model and one or more fabric color quantities are required.';
  end if;
  if jsonb_array_length(requested_color_ply_data -> 'colors') = 0
     or jsonb_array_length(requested_color_ply_data -> 'sizes') = 0 then
    raise exception 'A complete cutting story requires at least one size and one color with a positive ply count.';
  end if;
  combined_fabric_label := '';
  for fabric_line in
    select value from jsonb_array_elements(requested_fabric_lines)
  loop
    if trim(coalesce(fabric_line ->> 'quantity', '')) !~ '^[0-9]+(\.[0-9]{1,3})?$'
       or coalesce(fabric_line ->> 'unit', '') not in ('متر', 'توب')
       or length(trim(coalesce(fabric_line ->> 'name', ''))) = 0
       or length(trim(coalesce(fabric_line ->> 'name', ''))) > 120
       or length(trim(coalesce(fabric_line ->> 'fabric_type', ''))) > 120
       or (nullif(trim(coalesce(fabric_line ->> 'fabric_id', '')), '') is null
         and length(trim(coalesce(fabric_line ->> 'color_name', ''))) = 0)
       or length(trim(coalesce(fabric_line ->> 'color_name', ''))) > 64 then
      raise exception 'Each fabric color must have a name, a valid unit, and a positive quantity.';
    end if;
    line_quantity := (fabric_line ->> 'quantity')::numeric;
    if line_quantity <= 0 then
      raise exception 'Fabric color quantities must be positive.';
    end if;
    if fabric_line ->> 'unit' = 'توب' and line_quantity <> trunc(line_quantity) then
      raise exception 'Fabric quantities measured in tobs must be whole numbers.';
    end if;

    if nullif(trim(coalesce(fabric_line ->> 'fabric_id', '')), '') is not null then
      select * into selected_fabric
      from public.factory_fabrics
      where id = (fabric_line ->> 'fabric_id')::uuid;
      if not found then
        raise exception 'The selected fabric stock item no longer exists.';
      end if;
      if selected_fabric.stock_scope <> 'incoming'
         or selected_fabric.customer_id is distinct from requested_customer_id
         or selected_fabric.name <> trim(fabric_line ->> 'name')
         or selected_fabric.fabric_type <> trim(coalesce(fabric_line ->> 'fabric_type', ''))
         or selected_fabric.unit <> fabric_line ->> 'unit'
         or selected_fabric.color_name <> coalesce(fabric_line ->> 'color_name', '') then
        raise exception 'Each selected color must match available incoming stock assigned to this client.';
      end if;
      if selected_fabric.quantity_available < line_quantity then
        raise exception 'The available stock is insufficient for one or more selected colors.';
      end if;
    elsif length(trim(coalesce(fabric_line ->> 'source', ''))) = 0
       or length(trim(coalesce(fabric_line ->> 'source', ''))) > 120 then
      raise exception 'External fabric lines require a valid source name.';
    end if;

    if first_fabric_line is null then
      first_fabric_line := fabric_line;
      first_fabric_id := nullif(trim(coalesce(fabric_line ->> 'fabric_id', '')), '')::uuid;
      first_fabric_quantity := line_quantity;
      fabric_unit := fabric_line ->> 'unit';
      if fabric_unit = 'توب' then first_bolt_count := line_quantity::integer; end if;
    end if;
    combined_fabric_label := concat_ws(
      '، ',
      nullif(combined_fabric_label, ''),
      format('%s (%s)', coalesce(nullif(trim(fabric_line ->> 'name'), ''), 'قماش خارجي'),
        coalesce(nullif(trim(fabric_line ->> 'color_name'), ''), 'غير محدد'))
    );
  end loop;

  if exists (
    select 1
    from jsonb_array_elements(requested_fabric_lines) as line(value)
    join public.factory_fabrics as stock
      on stock.id = nullif(trim(coalesce(line.value ->> 'fabric_id', '')), '')::uuid
    group by stock.id, stock.quantity_available
    having sum((line.value ->> 'quantity')::numeric) > stock.quantity_available
  ) then
    raise exception 'The combined quantity for a selected fabric color exceeds available stock.';
  end if;

  select *
    into matched_customer
  from public.factory_clients
  where id = requested_customer_id
  for key share;
  if not found then
    raise exception 'The selected factory customer does not exist.';
  end if;

  if requested_source_order_id is not null then
    select * into source_model
    from public.orders
    where id = requested_source_order_id
      and customer_id = matched_customer.id
      and factory_model_code is not null
    for key share;
    if not found then
      raise exception 'The source model could not be found for the selected client.';
    end if;
  end if;
  if requested_set_component not in ('whole', 'tshirt', 'pants') then
    raise exception 'Choose a valid garment component for this cutting story.';
  end if;
  if requested_set_component <> 'whole'
     and not (
       (source_model.id is not null
         and source_model.model_type = 'set'
         and source_model.cutting_mode = 'separate')
       or (requested_separate_set_group
         and requested_source_order_id is null
         and requested_catalog_model_id is null
         and requested_cutting_request_id is null)
     ) then
    raise exception 'Separate component cutting is only available for separate-cut set models.';
  end if;
  if requested_catalog_model_id is not null then
    select * into catalog_model
    from public.factory_model_catalog
    where id = requested_catalog_model_id
      and customer_id = matched_customer.id
    for update;
    if not found then
      raise exception 'The catalog model could not be found for the selected client.';
    end if;
  end if;
  if requested_source_order_id is not null and requested_catalog_model_id is not null then
    raise exception 'A cutting story can reference either a catalog model or an existing order, not both.';
  end if;
  if requested_cutting_request_id is not null then
    select * into cutting_request
    from public.factory_cutting_requests
    where id = requested_cutting_request_id
      and status = 'pending'
      and archived_at is null
      and source_order_id is not distinct from requested_source_order_id
      and catalog_model_id is not distinct from requested_catalog_model_id
      and customer_id = matched_customer.id
    for update;
    if not found then
      raise exception 'The cutting request is no longer pending or does not match this model.';
    end if;
    select jsonb_agg(jsonb_build_object(
      'fabric_id', fabric.id,
      'name', fabric.name,
      'fabric_type', fabric.fabric_type,
      'color_name', fabric.color_name,
      'color_hex', fabric.color_hex,
      'quantity', reservation.quantity,
      'unit', fabric.unit,
      'source', ''
    ) order by fabric.id)
      into saved_fabric_lines
    from public.factory_cutting_request_reservations as reservation
    join public.factory_fabrics as fabric on fabric.id = reservation.fabric_id
    where reservation.request_id = requested_cutting_request_id;
  end if;

  select coalesce(nullif(trim(name), ''), username)
    into submitted_by_name
  from public.users
  where id = auth.uid()
    and role in ('admin', 'cutting')
    and status = 'active';
  if not found then
    raise exception 'The active admin or cutting supervisor profile could not be identified.';
  end if;

  select breakdown.normalized_sizes, breakdown.normalized_colors,
         breakdown.total_pieces, breakdown.total_plys
    into normalized_sizes, normalized_colors, cut_total, total_plys
  from public.calculate_factory_cutting_breakdown(requested_size_data, requested_color_ply_data) as breakdown;
  if cut_total < 1 or total_plys < 1 then
    raise exception 'A complete cutting story requires at least one size, one color, and a positive ply count.';
  end if;

  if requested_set_component in ('tshirt', 'pants') then
    component_cutting_data := jsonb_build_object(
      requested_set_component,
      jsonb_build_object(
        'size_data', normalized_sizes,
        'color_ply_data', requested_color_ply_data,
        'total_pieces', cut_total,
        'ply_count', total_plys,
        'fabric', combined_fabric_label,
        'fabric_details', trim(coalesce(requested_fabric_details, '')),
        'fabric_id', first_fabric_id,
        'fabric_quantity', first_fabric_quantity,
        'fabric_unit', fabric_unit,
        'fabric_lines', coalesce(saved_fabric_lines, requested_fabric_lines),
        'cutter_name', submitted_by_name,
        'technical_notes', trim(coalesce(requested_technical_notes, ''))
      )
    );
  end if;

  insert into public.factory_cutting_stories (
    id, customer_id, customer_name, submitted_by, submitted_by_name,
    model_name, model_number, source_order_id, catalog_model_id, factory_model_code, size_data, color_ply_data, total_pieces, ply_count,
    fabric, fabric_details, fabric_id, fabric_quantity, bolt_count, fabric_unit, fabric_lines, cutting_request_id,
    technical_notes, model_image_url, set_component, set_group_id, component_cutting_data
  )
  values (
    requested_order_id, matched_customer.id, matched_customer.name, auth.uid(), submitted_by_name,
    case when requested_catalog_model_id is not null then catalog_model.model_name
      when requested_source_order_id is not null then
      coalesce(nullif(trim(source_model.model_name), ''), nullif(trim(source_model.model_number), ''), requested_model_name)
      else coalesce(nullif(trim(coalesce(requested_model_name, '')), ''),
                    nullif(trim(coalesce(requested_model_number, '')), '')) end,
    coalesce(nullif(trim(requested_model_number), ''), catalog_model.client_model_code, ''),
    requested_source_order_id, requested_catalog_model_id,
    coalesce(catalog_model.factory_model_code, source_model.factory_model_code, ''),
    normalized_sizes, requested_color_ply_data, cut_total, total_plys,
    combined_fabric_label, trim(coalesce(requested_fabric_details, '')),
    first_fabric_id, first_fabric_quantity, first_bolt_count, fabric_unit,
    coalesce(saved_fabric_lines, requested_fabric_lines), requested_cutting_request_id,
    trim(coalesce(requested_technical_notes, '')),
    coalesce(nullif(trim(coalesce(requested_model_image_url, '')), ''),
      case when requested_catalog_model_id is not null then catalog_model.model_image_url end,
      case when requested_source_order_id is not null then source_model.model_image_url end, ''),
    requested_set_component,
    coalesce(source_model.parent_order_id, source_model.id, requested_catalog_model_id, requested_order_id),
    component_cutting_data
  );
  if requested_cutting_request_id is not null then
    update public.factory_cutting_requests
    set status = 'submitted',
        completed_story_id = requested_order_id,
        submitted_at = now()
    where id = requested_cutting_request_id
      and status = 'pending';
    if not found then
      raise exception 'The cutting request changed while its story was being submitted.';
    end if;
  end if;
  if requested_catalog_model_id is not null
     and length(trim(coalesce(requested_model_number, ''))) > 0
     and requested_model_number is distinct from catalog_model.client_model_code then
    update public.factory_model_catalog
    set client_model_code = trim(requested_model_number)
    where id = requested_catalog_model_id;
  end if;

  return cut_total;
end;
$$;

create or replace function public.submit_factory_set_component_cutting(
  requested_order_id uuid,
  requested_component text,
  requested_size_data jsonb,
  requested_color_ply_data jsonb,
  requested_fabric_lines jsonb,
  requested_fabric_details text,
  requested_technical_notes text,
  requested_cutter_name text
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  cutting_stage public.production_stages%rowtype;
  sewing_stage public.production_stages%rowtype;
  selected_fabric public.factory_fabrics%rowtype;
  calculated_sizes jsonb;
  normalized_colors text;
  component_total integer;
  total_plys integer;
  current_components jsonb;
  component_data jsonb;
  first_component text;
  has_tshirt_data boolean;
  has_pants_data boolean;
  tshirt_quantity integer;
  pants_quantity integer;
  matched_quantity integer;
  line jsonb;
  line_quantity numeric(14, 3);
  stock_fabric_id uuid;
  stock_quantity numeric(14, 3);
  reserved_quantity numeric(14, 3);
  fabric_label text := '';
begin
  if not (
    public.is_active_factory_admin()
    or public.has_active_factory_role(array['cutting'])
  ) then
    raise exception 'Only active admins or cutting supervisors can continue set cutting.';
  end if;
  if requested_order_id is null
     or requested_component is null
     or requested_component not in ('tshirt', 'pants')
     or requested_size_data is null
     or coalesce(jsonb_typeof(requested_size_data), '') <> 'object'
     or requested_color_ply_data is null
     or coalesce(jsonb_typeof(requested_color_ply_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'colors'), '') <> 'array'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'sizes'), '') <> 'array'
     or coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
     or jsonb_array_length(coalesce(requested_fabric_lines, '[]'::jsonb)) not between 1 and 100
     or length(coalesce(requested_fabric_details, '')) > 240
     or length(coalesce(requested_technical_notes, '')) > 2000
     or length(coalesce(requested_cutter_name, '')) > 120 then
    raise exception 'A valid set component, size distribution, and fabric details are required.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null then
    raise exception 'The active set order was not found.';
  end if;
  if current_order.model_type <> 'set' or current_order.cutting_mode <> 'separate' then
    raise exception 'Only separately cut set models can continue with another component.';
  end if;
  if current_order.status not in (
    'تم القص', 'قيد الانتظار', 'قيد الفرش', 'تم الفرش', 'جاهز للقص',
    'في انتظار الخياطة', 'جاري الخياطة', 'في انتظار استكمال القص'
  ) then
    raise exception 'The set is closed or has moved beyond the cutting and sewing stages.';
  end if;

  component_data := coalesce(current_order.component_cutting_data, '{}'::jsonb);
  current_components := coalesce(current_order.component_quantities, '{"tshirt":0,"pants":0}'::jsonb);
  has_tshirt_data := component_data ? 'tshirt';
  has_pants_data := component_data ? 'pants';
  if has_tshirt_data or has_pants_data then
    tshirt_quantity := case when has_tshirt_data
      then greatest(coalesce((component_data -> 'tshirt' ->> 'total_pieces')::integer, 0), 0) else 0 end;
    pants_quantity := case when has_pants_data
      then greatest(coalesce((component_data -> 'pants' ->> 'total_pieces')::integer, 0), 0) else 0 end;
  else
    tshirt_quantity := greatest(coalesce((current_components ->> 'tshirt')::integer, 0), 0);
    pants_quantity := greatest(coalesce((current_components ->> 'pants')::integer, 0), 0);
  end if;
  if (tshirt_quantity > 0) = (pants_quantity > 0) then
    raise exception 'Exactly one component must be cut before its matching component can be added.';
  end if;
  first_component := case when tshirt_quantity > 0 then 'tshirt' else 'pants' end;
  if requested_component = first_component then
    raise exception 'This component is already recorded; choose the missing component.';
  end if;

  select *
    into cutting_stage
  from public.production_stages
  where order_id = requested_order_id
    and stage_name = 'cutting'
  for update;
  if not found then
    raise exception 'The cutting stage for this set could not be found.';
  end if;

  select breakdown.normalized_sizes, breakdown.normalized_colors,
         breakdown.total_pieces, breakdown.total_plys
    into calculated_sizes, normalized_colors, component_total, total_plys
  from public.calculate_factory_cutting_breakdown(requested_size_data, requested_color_ply_data) as breakdown;
  if component_total < 1 or total_plys < 1 then
    raise exception 'The component requires at least one size, one color, and a positive ply count.';
  end if;

  for line in
    select value from jsonb_array_elements(requested_fabric_lines)
  loop
    if trim(coalesce(line ->> 'quantity', '')) !~ '^[0-9]+(\.[0-9]{1,3})?$'
       or coalesce(line ->> 'unit', '') not in ('متر', 'توب')
       or length(trim(coalesce(line ->> 'name', ''))) not between 1 and 120
       or length(trim(coalesce(line ->> 'fabric_type', ''))) > 120
       or length(trim(coalesce(line ->> 'color_name', ''))) > 64 then
      raise exception 'Each component fabric line requires a valid name, color, unit, and quantity.';
    end if;
    line_quantity := (line ->> 'quantity')::numeric;
    if line_quantity <= 0 or (line ->> 'unit' = 'توب' and line_quantity <> trunc(line_quantity)) then
      raise exception 'Component fabric quantities must be positive and tobs must be whole numbers.';
    end if;
    fabric_label := concat_ws(
      '، ', nullif(fabric_label, ''),
      format('%s (%s)', trim(line ->> 'name'), coalesce(nullif(trim(line ->> 'color_name'), ''), 'غير محدد'))
    );
    if nullif(trim(coalesce(line ->> 'fabric_id', '')), '') is null then
      if length(trim(coalesce(line ->> 'source', ''))) not between 1 and 120
         or length(trim(coalesce(line ->> 'color_name', ''))) = 0 then
        raise exception 'External fabric lines require a source and color name.';
      end if;
    else
      select * into selected_fabric
      from public.factory_fabrics
      where id = (line ->> 'fabric_id')::uuid
      for update;
      if not found
         or selected_fabric.stock_scope <> 'incoming'
         or selected_fabric.customer_id is distinct from current_order.customer_id
         or selected_fabric.name is distinct from trim(line ->> 'name')
         or selected_fabric.fabric_type is distinct from trim(coalesce(line ->> 'fabric_type', ''))
         or selected_fabric.color_name is distinct from trim(coalesce(line ->> 'color_name', ''))
         or selected_fabric.unit is distinct from line ->> 'unit' then
        raise exception 'Selected component fabric does not match available stock assigned to this client.';
      end if;
    end if;
  end loop;

  for stock_fabric_id in
    select distinct (line.value ->> 'fabric_id')::uuid
    from jsonb_array_elements(requested_fabric_lines) as line(value)
    where nullif(trim(coalesce(line.value ->> 'fabric_id', '')), '') is not null
    order by (line.value ->> 'fabric_id')::uuid
  loop
    select * into selected_fabric
    from public.factory_fabrics
    where id = stock_fabric_id
    for update;
    select coalesce(sum((line.value ->> 'quantity')::numeric), 0)
      into stock_quantity
    from jsonb_array_elements(requested_fabric_lines) as line(value)
    where (line.value ->> 'fabric_id')::uuid = stock_fabric_id;
    select coalesce(sum(quantity), 0)
      into reserved_quantity
    from public.factory_cutting_request_reservations
    where fabric_id = stock_fabric_id;
    if selected_fabric.quantity_available - reserved_quantity < stock_quantity then
      raise exception 'Not enough unreserved fabric remains for this set component.';
    end if;
    update public.factory_fabrics
    set quantity_available = quantity_available - stock_quantity,
        updated_at = now()
    where id = stock_fabric_id;
    insert into public.factory_fabric_transactions (
      fabric_id, order_id, transaction_type, quantity, notes, actor_id
    ) values (
      stock_fabric_id, requested_order_id, 'withdrawal', stock_quantity,
      case requested_component when 'tshirt' then 'سحب خامة لاستكمال قص التيشيرت' else 'سحب خامة لاستكمال قص البنطلون' end,
      auth.uid()
    );
  end loop;

  if component_data -> first_component is null then
    component_data := jsonb_set(component_data, array[first_component], jsonb_build_object(
      'size_data', to_jsonb(current_order.sizes),
      'color_ply_data', cutting_stage.color_ply_data,
      'total_pieces', case when first_component = 'tshirt' then tshirt_quantity else pants_quantity end,
      'ply_count', cutting_stage.layer_count,
      'fabric', cutting_stage.fabric,
      'fabric_details', cutting_stage.fabric_details,
      'fabric_id', cutting_stage.fabric_id,
      'fabric_quantity', cutting_stage.fabric_quantity,
      'fabric_unit', coalesce(nullif(cutting_stage.external_fabric_unit, ''), 'متر'),
      'fabric_lines', cutting_stage.fabric_lines,
      'cutter_name', cutting_stage.cutter_name,
      'technical_notes', cutting_stage.technical_notes
    ));
  end if;
  component_data := jsonb_set(component_data, array[requested_component], jsonb_build_object(
    'size_data', calculated_sizes,
    'color_ply_data', requested_color_ply_data,
    'total_pieces', component_total,
    'ply_count', total_plys,
    'fabric', fabric_label,
    'fabric_details', trim(coalesce(requested_fabric_details, '')),
    'fabric_id', null,
    'fabric_quantity', 0,
    'fabric_unit', null,
    'fabric_lines', requested_fabric_lines,
    'cutter_name', trim(coalesce(requested_cutter_name, '')),
    'technical_notes', trim(coalesce(requested_technical_notes, ''))
  ));

  if requested_component = 'tshirt' then
    tshirt_quantity := component_total;
  else
    pants_quantity := component_total;
  end if;
  matched_quantity := least(tshirt_quantity, pants_quantity);
  current_components := jsonb_build_object('tshirt', tshirt_quantity, 'pants', pants_quantity);

  update public.orders
  set component_quantities = current_components,
      component_cutting_data = component_data,
      total_pieces = matched_quantity,
      original_total_pieces = matched_quantity
  where id = requested_order_id;

  update public.production_stages
  set target_quantity = greatest(tshirt_quantity, pants_quantity),
      completed_quantity = greatest(tshirt_quantity, pants_quantity),
      fabric = concat_ws(E'\n',
        'تيشيرت: ' || coalesce(component_data -> 'tshirt' ->> 'fabric', '—'),
        'بنطلون: ' || coalesce(component_data -> 'pants' ->> 'fabric', '—')),
      fabric_details = concat_ws(E'\n',
        'تيشيرت: ' || coalesce(component_data -> 'tshirt' ->> 'fabric_details', ''),
        'بنطلون: ' || coalesce(component_data -> 'pants' ->> 'fabric_details', '')),
      layer_count = total_plys + coalesce((component_data -> first_component ->> 'ply_count')::integer, 0),
      technical_notes = concat_ws(E'\n',
        nullif(component_data -> 'tshirt' ->> 'technical_notes', ''),
        nullif(component_data -> 'pants' ->> 'technical_notes', '')),
      status = 'مكتمل',
      updated_at = now()
  where order_id = requested_order_id
    and stage_name = 'cutting';

  select *
    into sewing_stage
  from public.production_stages
  where order_id = requested_order_id
    and stage_name = 'sewing'
  for update;
  if found
     and sewing_stage.status = 'مكتمل'
     and current_order.status = 'في انتظار استكمال القص'
     and (
       tshirt_quantity > coalesce((current_order.sewing_component_quantities ->> 'tshirt')::integer, 0)
       or pants_quantity > coalesce((current_order.sewing_component_quantities ->> 'pants')::integer, 0)
     ) then
    update public.orders
    set status = 'تم القص',
        sewing_component_in_progress = null
    where id = requested_order_id;
    update public.production_stages
    set status = 'معلق',
        target_quantity = case
          when tshirt_quantity > coalesce((current_order.sewing_component_quantities ->> 'tshirt')::integer, 0)
            then tshirt_quantity - coalesce((current_order.sewing_component_quantities ->> 'tshirt')::integer, 0)
          else pants_quantity - coalesce((current_order.sewing_component_quantities ->> 'pants')::integer, 0)
        end,
        completed_quantity = 0,
        updated_at = now()
    where id = sewing_stage.id;
  end if;

  update public.factory_cutting_stories
  set total_pieces = matched_quantity,
      component_cutting_data = component_data
  where approved_order_id = requested_order_id;

  return matched_quantity;
end;
$$;

create or replace function public.submit_factory_pending_set_component_cutting(
  requested_story_id uuid,
  requested_component text,
  requested_size_data jsonb,
  requested_color_ply_data jsonb,
  requested_fabric_lines jsonb,
  requested_fabric_details text,
  requested_technical_notes text,
  requested_cutter_name text
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  story public.factory_cutting_stories%rowtype;
  source_model public.orders%rowtype;
  cutting_request public.factory_cutting_requests%rowtype;
  selected_fabric public.factory_fabrics%rowtype;
  component_data jsonb;
  calculated_sizes jsonb;
  component_total integer;
  total_plys integer;
  tshirt_quantity integer := 0;
  pants_quantity integer := 0;
  matched_quantity integer;
  first_component text;
  submitted_by_name text;
  fabric_label text := '';
  fabric_line jsonb;
  line_quantity numeric(14, 3);
  stock_fabric_id uuid;
  stock_quantity numeric(14, 3);
  other_reserved_quantity numeric(14, 3);
  request_reserved_quantity numeric(14, 3);
  has_reservations boolean := false;
begin
  if not (
    public.is_active_factory_admin()
    or public.has_active_factory_role(array['cutting'])
  ) then
    raise exception 'Only active admins or cutting supervisors can continue a pending set story.';
  end if;
  if requested_story_id is null
     or requested_component is null
     or requested_component not in ('tshirt', 'pants')
     or requested_size_data is null
     or coalesce(jsonb_typeof(requested_size_data), '') <> 'object'
     or requested_color_ply_data is null
     or coalesce(jsonb_typeof(requested_color_ply_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'colors'), '') <> 'array'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'sizes'), '') <> 'array'
     or coalesce(requested_color_ply_data ->> 'type', '') not in ('men', 'women', 'children')
     or coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
     or jsonb_array_length(coalesce(requested_fabric_lines, '[]'::jsonb)) not between 1 and 100
     or length(coalesce(requested_fabric_details, '')) > 240
     or length(coalesce(requested_technical_notes, '')) > 2000
     or length(coalesce(requested_cutter_name, '')) > 120 then
    raise exception 'A valid pending story, set component, size distribution, and fabric details are required.';
  end if;
  if jsonb_array_length(requested_color_ply_data -> 'colors') = 0
     or jsonb_array_length(requested_color_ply_data -> 'sizes') = 0 then
    raise exception 'The component requires at least one size and one color with a positive ply count.';
  end if;

  select *
    into story
  from public.factory_cutting_stories
  where id = requested_story_id
  for update;
  if not found or story.status <> 'pending'
     or story.approved_order_id is not null
     or story.archived_at is not null
     or story.customer_id is null
     or story.catalog_model_id is not null then
    raise exception 'The pending set cutting story is unavailable for completion.';
  end if;

  component_data := coalesce(story.component_cutting_data, '{}'::jsonb);
  if story.source_order_id is not null then
    select *
      into source_model
    from public.orders
    where id = story.source_order_id
      and customer_id = story.customer_id
    for key share;
    if not found
       or source_model.archived_at is not null
       or source_model.workflow_archived_at is not null
       or source_model.model_type <> 'set'
       or source_model.cutting_mode <> 'separate' then
      raise exception 'Only an active, separately cut set model can continue this story.';
    end if;
  elsif story.set_component not in ('tshirt', 'pants') then
    raise exception 'A new separate-cut set story must begin with either its T-shirt or pants component.';
  end if;

  tshirt_quantity := greatest(coalesce((component_data -> 'tshirt' ->> 'total_pieces')::integer, 0), 0);
  pants_quantity := greatest(coalesce((component_data -> 'pants' ->> 'total_pieces')::integer, 0), 0);
  if tshirt_quantity = 0 and pants_quantity = 0
     and story.set_component in ('tshirt', 'pants') then
    first_component := story.set_component;
    if first_component = 'tshirt' then
      tshirt_quantity := story.total_pieces;
    else
      pants_quantity := story.total_pieces;
    end if;
  elsif (tshirt_quantity > 0) <> (pants_quantity > 0) then
    first_component := case when tshirt_quantity > 0 then 'tshirt' else 'pants' end;
  end if;
  if first_component is null then
    raise exception 'This story must contain exactly one recorded component before it can be continued.';
  end if;
  if requested_component = first_component then
    raise exception 'This component is already recorded; choose the missing part of the set.';
  end if;

  select breakdown.normalized_sizes, breakdown.total_pieces, breakdown.total_plys
    into calculated_sizes, component_total, total_plys
  from public.calculate_factory_cutting_breakdown(requested_size_data, requested_color_ply_data) as breakdown;
  if component_total < 1 or total_plys < 1 then
    raise exception 'The component requires at least one size, one color, and a positive ply count.';
  end if;

  for fabric_line in
    select value from jsonb_array_elements(requested_fabric_lines)
  loop
    if trim(coalesce(fabric_line ->> 'quantity', '')) !~ '^[0-9]+(\.[0-9]{1,3})?$'
       or coalesce(fabric_line ->> 'unit', '') not in ('متر', 'توب')
       or length(trim(coalesce(fabric_line ->> 'name', ''))) not between 1 and 120
       or length(trim(coalesce(fabric_line ->> 'fabric_type', ''))) > 120
       or length(trim(coalesce(fabric_line ->> 'color_name', ''))) > 64 then
      raise exception 'Each component fabric line requires a valid name, color, unit, and quantity.';
    end if;
    line_quantity := (fabric_line ->> 'quantity')::numeric;
    if line_quantity <= 0 or (fabric_line ->> 'unit' = 'توب' and line_quantity <> trunc(line_quantity)) then
      raise exception 'Component fabric quantities must be positive and tobs must be whole numbers.';
    end if;
    if nullif(trim(coalesce(fabric_line ->> 'fabric_id', '')), '') is null then
      if length(trim(coalesce(fabric_line ->> 'source', ''))) not between 1 and 120
         or length(trim(coalesce(fabric_line ->> 'color_name', ''))) = 0 then
        raise exception 'External component fabric lines require a source and color name.';
      end if;
    else
      select * into selected_fabric
      from public.factory_fabrics
      where id = (fabric_line ->> 'fabric_id')::uuid;
      if not found
         or selected_fabric.stock_scope <> 'incoming'
         or selected_fabric.customer_id is distinct from story.customer_id
         or selected_fabric.name is distinct from trim(fabric_line ->> 'name')
         or selected_fabric.fabric_type is distinct from trim(coalesce(fabric_line ->> 'fabric_type', ''))
         or selected_fabric.color_name is distinct from trim(coalesce(fabric_line ->> 'color_name', ''))
         or selected_fabric.unit is distinct from fabric_line ->> 'unit' then
        raise exception 'Selected component fabric does not match available stock assigned to this client.';
      end if;
    end if;
    fabric_label := concat_ws(
      '، ', nullif(fabric_label, ''),
      format('%s (%s)', trim(fabric_line ->> 'name'),
        coalesce(nullif(trim(fabric_line ->> 'color_name'), ''), 'غير محدد'))
    );
  end loop;

  if story.cutting_request_id is not null then
    select *
      into cutting_request
    from public.factory_cutting_requests
    where id = story.cutting_request_id
      and completed_story_id = story.id
      and status = 'submitted'
    for update;
    if not found then
      raise exception 'The original cutting request no longer matches this pending story.';
    end if;
    select exists (
      select 1
      from public.factory_cutting_request_reservations
      where request_id = story.cutting_request_id
    ) into has_reservations;
  end if;

  select coalesce(nullif(trim(name), ''), username)
    into submitted_by_name
  from public.users
  where id = auth.uid()
    and role in ('admin', 'cutting')
    and status = 'active';
  if not found then
    raise exception 'The active admin or cutting supervisor profile could not be identified.';
  end if;

  for stock_fabric_id in
    select distinct (line.value ->> 'fabric_id')::uuid
    from jsonb_array_elements(requested_fabric_lines) as line(value)
    where nullif(trim(coalesce(line.value ->> 'fabric_id', '')), '') is not null
    order by (line.value ->> 'fabric_id')::uuid
  loop
    select * into selected_fabric
    from public.factory_fabrics
    where id = stock_fabric_id
    for update;
    if not found then
      raise exception 'A selected fabric stock item no longer exists.';
    end if;
    select coalesce(sum((line.value ->> 'quantity')::numeric), 0)
      into stock_quantity
    from jsonb_array_elements(requested_fabric_lines) as line(value)
    where (line.value ->> 'fabric_id')::uuid = stock_fabric_id;
    select coalesce(sum(quantity), 0)
      into other_reserved_quantity
    from public.factory_cutting_request_reservations
    where fabric_id = stock_fabric_id
      and (not has_reservations or request_id <> story.cutting_request_id);
    if has_reservations then
      select coalesce(sum(quantity), 0)
        into request_reserved_quantity
      from public.factory_cutting_request_reservations
      where fabric_id = stock_fabric_id
        and request_id = story.cutting_request_id;
      if selected_fabric.quantity_available - other_reserved_quantity
         < request_reserved_quantity + stock_quantity then
        raise exception 'Not enough unreserved fabric remains for this set component.';
      end if;
      insert into public.factory_cutting_request_reservations (request_id, fabric_id, quantity)
      values (story.cutting_request_id, stock_fabric_id, stock_quantity)
      on conflict (request_id, fabric_id) do update
      set quantity = public.factory_cutting_request_reservations.quantity + excluded.quantity;
    elsif selected_fabric.quantity_available - other_reserved_quantity < stock_quantity then
      raise exception 'Not enough unreserved fabric remains for this set component.';
    end if;
  end loop;

  if component_data -> first_component is null then
    component_data := jsonb_set(component_data, array[first_component], jsonb_build_object(
      'size_data', story.size_data,
      'color_ply_data', story.color_ply_data,
      'total_pieces', case when first_component = 'tshirt' then tshirt_quantity else pants_quantity end,
      'ply_count', story.ply_count,
      'fabric', story.fabric,
      'fabric_details', story.fabric_details,
      'fabric_id', story.fabric_id,
      'fabric_quantity', story.fabric_quantity,
      'fabric_unit', story.fabric_unit,
      'fabric_lines', story.fabric_lines,
      'cutter_name', story.submitted_by_name,
      'technical_notes', story.technical_notes
    ));
  end if;
  component_data := jsonb_set(component_data, array[requested_component], jsonb_build_object(
    'size_data', calculated_sizes,
    'color_ply_data', requested_color_ply_data,
    'total_pieces', component_total,
    'ply_count', total_plys,
    'fabric', fabric_label,
    'fabric_details', trim(coalesce(requested_fabric_details, '')),
    'fabric_id', null,
    'fabric_quantity', 0,
    'fabric_unit', null,
    'fabric_lines', requested_fabric_lines,
    'cutter_name', coalesce(nullif(trim(requested_cutter_name), ''), submitted_by_name),
    'technical_notes', trim(coalesce(requested_technical_notes, ''))
  ));

  if requested_component = 'tshirt' then
    tshirt_quantity := component_total;
  else
    pants_quantity := component_total;
  end if;
  matched_quantity := least(tshirt_quantity, pants_quantity);

  update public.factory_cutting_stories
  set component_cutting_data = component_data,
      set_component = 'whole',
      total_pieces = case
        when matched_quantity > 0 then matched_quantity
        else greatest(tshirt_quantity, pants_quantity)
      end,
      ply_count = ply_count + total_plys,
      fabric = concat_ws(E'\n',
        nullif(trim(fabric), ''),
        case when requested_component = 'tshirt' then 'تيشيرت: ' else 'بنطلون: ' end || fabric_label),
      fabric_details = concat_ws(E'\n',
        nullif(trim(fabric_details), ''),
        case when length(trim(coalesce(requested_fabric_details, ''))) > 0
          then (case when requested_component = 'tshirt' then 'تيشيرت: ' else 'بنطلون: ' end)
            || trim(requested_fabric_details)
          else null end),
      fabric_lines = coalesce(fabric_lines, '[]'::jsonb) || requested_fabric_lines,
      technical_notes = concat_ws(E'\n',
        nullif(trim(technical_notes), ''),
        nullif(trim(coalesce(requested_technical_notes, '')), ''))
  where id = story.id
    and status = 'pending'
    and approved_order_id is null;
  if not found then
    raise exception 'The cutting story changed while the second set component was being saved.';
  end if;

  return matched_quantity;
end;
$$;

create or replace function public.admin_approve_factory_cutting_story(
  requested_story_id uuid,
  requested_action text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  story public.factory_cutting_stories%rowtype;
  customer public.factory_clients%rowtype;
  source_model public.orders%rowtype;
  catalog_model public.factory_model_catalog%rowtype;
  resolved_parent_order_id uuid;
  resolved_model_serial bigint;
  new_order_id uuid := gen_random_uuid();
  resolved_order_quantity integer;
  resolved_fabric_name text;
  order_status text;
  resolved_model_type text := 'single_tshirt';
  resolved_cutting_mode text := 'shared';
  resolved_component_quantities jsonb := '{"tshirt":0,"pants":0}'::jsonb;
  story_tshirt_quantity integer := 0;
  story_pants_quantity integer := 0;
  colors text;
  color_names jsonb;
  reservation record;
  has_reservations boolean := false;
  first_reserved_fabric_id uuid;
  first_reserved_quantity numeric(14, 3);
  first_reserved_unit text;
  reserved_fabric_details text := '';
  current_fabric public.factory_fabrics%rowtype;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can approve cutting stories.';
  end if;
  if requested_story_id is null
     or requested_action is null
     or requested_action not in ('add_to_models', 'send_to_sewing') then
    raise exception 'Choose a valid cutting story and approval action.';
  end if;

  select *
    into story
  from public.factory_cutting_stories
  where id = requested_story_id
  for update;
  if not found then
    raise exception 'The cutting story was not found.';
  end if;
  if story.status <> 'pending' or story.approved_order_id is not null then
    raise exception 'This cutting story has already been reviewed.';
  end if;
  if story.customer_id is null then
    raise exception 'The original client profile is no longer available.';
  end if;
  if story.source_order_id is not null then
    select * into source_model
    from public.orders
    where id = story.source_order_id
      and customer_id = story.customer_id
    for key share;
    if not found then
      raise exception 'The source model for this cutting story no longer exists.';
    end if;
    if source_model.workflow_archived_at is not null then
      raise exception 'The source model has been operationally archived and cannot be approved.';
    end if;
    resolved_parent_order_id := coalesce(source_model.parent_order_id, source_model.id);
    resolved_model_serial := source_model.model_serial;
    resolved_model_type := source_model.model_type;
    resolved_cutting_mode := source_model.cutting_mode;
  elsif story.catalog_model_id is null
     and (story.set_component in ('tshirt', 'pants')
       or story.component_cutting_data ? 'tshirt'
       or story.component_cutting_data ? 'pants') then
    resolved_model_type := 'set';
    resolved_cutting_mode := 'separate';
  end if;
  if story.catalog_model_id is not null then
    select * into catalog_model
    from public.factory_model_catalog
    where id = story.catalog_model_id
      and customer_id = story.customer_id
    for key share;
    if not found then
      raise exception 'The registered catalog model for this story no longer exists.';
    end if;
    if catalog_model.archived_at is not null then
      raise exception 'The registered catalog model has been archived and cannot be approved.';
    end if;
  end if;
  if resolved_model_type = 'set' then
    if resolved_cutting_mode = 'separate' then
      story_tshirt_quantity := greatest(
        coalesce((story.component_cutting_data -> 'tshirt' ->> 'total_pieces')::integer, 0), 0);
      story_pants_quantity := greatest(
        coalesce((story.component_cutting_data -> 'pants' ->> 'total_pieces')::integer, 0), 0);
      if story_tshirt_quantity > 0 and story_pants_quantity > 0 then
        if least(story_tshirt_quantity, story_pants_quantity) <> story.total_pieces then
          raise exception 'The pending set story total does not match its component quantities.';
        end if;
        resolved_order_quantity := least(story_tshirt_quantity, story_pants_quantity);
        resolved_component_quantities := jsonb_build_object(
          'tshirt', story_tshirt_quantity,
          'pants', story_pants_quantity
        );
      else
        if story.set_component not in ('tshirt', 'pants') then
          raise exception 'Choose either the T-shirt or pants component for a separate-cut set.';
        end if;
        resolved_component_quantities := jsonb_build_object(
          'tshirt', case when story.set_component = 'tshirt'
            then greatest(story_tshirt_quantity, story.total_pieces) else 0 end,
          'pants', case when story.set_component = 'pants'
            then greatest(story_pants_quantity, story.total_pieces) else 0 end
        );
        resolved_order_quantity := greatest(story_tshirt_quantity, story_pants_quantity, story.total_pieces);
      end if;
    else
      resolved_order_quantity := story.total_pieces;
      resolved_component_quantities := jsonb_build_object(
        'tshirt', story.total_pieces,
        'pants', story.total_pieces
      );
    end if;
  else
    resolved_order_quantity := story.total_pieces;
  end if;
  select exists (
    select 1
    from public.factory_cutting_request_reservations
    where request_id = story.cutting_request_id
  ) into has_reservations;
  if story.fabric_id is not null
     and not has_reservations
     and jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) = 0 then
    perform 1 from public.factory_fabrics where id = story.fabric_id for update;
    if not found then
      raise exception 'The selected fabric stock item no longer exists.';
    end if;
  end if;

  select *
    into customer
  from public.factory_clients
  where id = story.customer_id
  for key share;
  if not found then
    raise exception 'The original client profile no longer exists.';
  end if;

  select coalesce(string_agg(upper(trim(entry.value ->> 'color')), ', '), ''),
         coalesce(jsonb_object_agg(upper(trim(entry.value ->> 'color')), trim(entry.value ->> 'name'))
           filter (where length(trim(coalesce(entry.value ->> 'name', ''))) > 0), '{}'::jsonb)
    into colors, color_names
  from jsonb_array_elements(story.color_ply_data -> 'colors') as entry(value);

  order_status := case
    when requested_action = 'send_to_sewing' then 'في انتظار الخياطة'
    else 'تم القص'
  end;
  insert into public.orders (
    id, client_id, customer_id, model_name, model_number, model_serial, parent_order_id, factory_model_catalog_id, client_model_code, sender_name,
    colors, color_names, sizes, original_total_pieces, total_pieces,
    status, model_image_url, work_stages, model_type, cutting_mode,
    component_quantities, component_cutting_data
  )
  values (
    new_order_id, customer.user_id, customer.id, story.model_name, '',
    resolved_model_serial, resolved_parent_order_id, story.catalog_model_id,
    coalesce(trim(story.model_number), ''),
    story.submitted_by_name, colors, color_names, story.size_data::text,
    resolved_order_quantity, resolved_order_quantity, order_status,
    nullif(trim(story.model_image_url), ''),
    array['cutting', 'sewing', 'finishing']::text[],
    resolved_model_type, resolved_cutting_mode,
    resolved_component_quantities, story.component_cutting_data
  );

  if has_reservations then
    for reservation in
      select r.fabric_id, r.quantity, f.name, f.color_name, f.unit, f.quantity_available,
             f.stock_scope, f.customer_id
      from public.factory_cutting_request_reservations as r
      join public.factory_fabrics as f on f.id = r.fabric_id
      where r.request_id = story.cutting_request_id
      order by r.fabric_id
      for update of f, r
    loop
      if reservation.stock_scope <> 'incoming'
         or reservation.customer_id is distinct from story.customer_id then
        raise exception 'Reserved fabric stock no longer belongs to this client.';
      end if;
      if reservation.quantity_available < reservation.quantity then
        raise exception 'Reserved fabric stock is no longer sufficient for this cutting request.';
      end if;
      update public.factory_fabrics
      set quantity_available = quantity_available - reservation.quantity,
          updated_at = now()
      where id = reservation.fabric_id;
      insert into public.factory_fabric_transactions (
        fabric_id, order_id, transaction_type, quantity, notes, actor_id
      ) values (
        reservation.fabric_id, new_order_id, 'withdrawal', reservation.quantity,
        'استهلاك كمية محجوزة عند اعتماد قصة القص', auth.uid()
      );
      if first_reserved_fabric_id is null then
        first_reserved_fabric_id := reservation.fabric_id;
        first_reserved_quantity := reservation.quantity;
        first_reserved_unit := reservation.unit;
      end if;
      reserved_fabric_details := concat_ws(
        E'\n',
        nullif(reserved_fabric_details, ''),
        format('%s%s: %s %s',
          reservation.name,
          case when nullif(reservation.color_name, '') is null then '' else ' (' || reservation.color_name || ')' end,
          reservation.quantity,
          reservation.unit)
      );
    end loop;
    delete from public.factory_cutting_request_reservations
    where request_id = story.cutting_request_id;
    resolved_fabric_name := reserved_fabric_details;
  elsif jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0 then
    for reservation in
      select nullif(trim(coalesce(line.value ->> 'fabric_id', '')), '')::uuid as fabric_id,
             (line.value ->> 'quantity')::numeric as quantity,
             coalesce(nullif(trim(line.value ->> 'name'), ''),
               nullif(trim(line.value ->> 'source'), ''), 'قماش خارجي') as name,
             trim(coalesce(line.value ->> 'color_name', '')) as color_name,
             line.value ->> 'unit' as unit,
             nullif(trim(line.value ->> 'source'), '') as source
      from jsonb_array_elements(story.fabric_lines) as line(value)
      order by nullif(trim(coalesce(line.value ->> 'fabric_id', '')), '')
    loop
      if reservation.fabric_id is not null then
        select *
          into current_fabric
        from public.factory_fabrics
        where id = reservation.fabric_id
        for update;
        if not found then
          raise exception 'A selected fabric stock item no longer exists.';
        end if;
        if current_fabric.stock_scope <> 'incoming'
           or current_fabric.customer_id is distinct from story.customer_id
           or current_fabric.unit <> reservation.unit
           or current_fabric.color_name <> reservation.color_name then
          raise exception 'A selected fabric stock item no longer matches this client, color, or unit.';
        end if;
        if current_fabric.quantity_available < reservation.quantity then
          raise exception 'Available stock is no longer sufficient for a selected fabric color.';
        end if;
        update public.factory_fabrics
        set quantity_available = quantity_available - reservation.quantity,
            updated_at = now()
        where id = reservation.fabric_id;
        insert into public.factory_fabric_transactions (
          fabric_id, order_id, transaction_type, quantity, notes, actor_id
        ) values (
          reservation.fabric_id, new_order_id, 'withdrawal', reservation.quantity,
          format('سحب لون %s عند اعتماد قصة القص', reservation.color_name), auth.uid()
        );
      end if;
      if first_reserved_unit is null then
        first_reserved_quantity := reservation.quantity;
        first_reserved_unit := reservation.unit;
      end if;
      if first_reserved_fabric_id is null and reservation.fabric_id is not null then
        first_reserved_fabric_id := reservation.fabric_id;
      end if;
      reserved_fabric_details := concat_ws(
        E'\n',
        nullif(reserved_fabric_details, ''),
        format('%s · لون %s%s: %s %s',
          reservation.name,
          coalesce(nullif(reservation.color_name, ''), 'غير محدد'),
          case when reservation.source is null then '' else ' · مصدر ' || reservation.source end,
          reservation.quantity,
          reservation.unit)
      );
    end loop;
    resolved_fabric_name := reserved_fabric_details;
  else
    resolved_fabric_name := public.reconcile_factory_fabric_usage(
      new_order_id, story.fabric_id, story.fabric_quantity, story.fabric
    );
  end if;

  update public.production_stages
  set target_quantity = resolved_order_quantity,
      completed_quantity = resolved_order_quantity,
      fabric = resolved_fabric_name,
      fabric_details = case when has_reservations
          or jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0
        then concat_ws(E'\n', nullif(trim(story.fabric_details), ''), reserved_fabric_details)
        else story.fabric_details end,
      fabric_id = case when has_reservations
          or jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0
        then coalesce(first_reserved_fabric_id, story.fabric_id) else story.fabric_id end,
      external_fabric_source = case when has_reservations
          or jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0
        then ''
        when story.fabric_id is null then story.fabric else '' end,
      external_fabric_unit = case when has_reservations
          or jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0
        then ''
        when story.fabric_id is null then story.fabric_unit else '' end,
      fabric_quantity = case when has_reservations
          or jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0
        then coalesce(first_reserved_quantity, story.fabric_quantity) else story.fabric_quantity end,
      bolt_count = case when (has_reservations
          or jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0)
          and coalesce(first_reserved_unit, story.fabric_unit) = 'توب'
        then first_reserved_quantity::integer
        when has_reservations
          or jsonb_array_length(coalesce(story.fabric_lines, '[]'::jsonb)) > 0
        then 0 else story.bolt_count end,
      layer_count = story.ply_count,
      color_ply_data = story.color_ply_data,
      technical_notes = story.technical_notes,
      status = 'مكتمل',
      updated_at = now()
  where order_id = new_order_id and stage_name = 'cutting';
  if not found then
    raise exception 'The cutting stage could not be created for this story.';
  end if;

  if requested_action = 'send_to_sewing' then
    if resolved_model_type = 'set' and resolved_cutting_mode = 'separate' then
      update public.orders
      set sewing_component_in_progress = case
        when coalesce((resolved_component_quantities ->> 'tshirt')::integer, 0) > 0 then 'tshirt'
        else 'pants'
      end
      where id = new_order_id;
      update public.production_stages
      set target_quantity = case
            when coalesce((resolved_component_quantities ->> 'tshirt')::integer, 0) > 0
              then (resolved_component_quantities ->> 'tshirt')::integer
            else (resolved_component_quantities ->> 'pants')::integer
          end,
          updated_at = now()
      where order_id = new_order_id and stage_name = 'sewing';
    end if;
    update public.production_stages
    set status = 'متاح للخياطة',
        updated_at = now()
    where order_id = new_order_id and stage_name = 'sewing';
    if not found then
      raise exception 'The sewing stage could not be created for this story.';
    end if;
  end if;

  update public.factory_cutting_stories
  set status = case when requested_action = 'send_to_sewing' then 'sent_to_sewing' else 'added_to_models' end,
      approved_order_id = new_order_id,
      set_order_id = new_order_id,
      approved_action = requested_action,
      approved_by = auth.uid(),
      approved_at = now()
  where id = story.id and status = 'pending';
  if not found then
    raise exception 'The cutting story changed while it was being approved.';
  end if;
  return new_order_id;
end;
$$;

create or replace function public.admin_reject_factory_cutting_story(
  requested_story_id uuid
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can reject cutting stories.';
  end if;
  if requested_story_id is null then
    raise exception 'Choose a valid cutting story to reject.';
  end if;

  update public.factory_cutting_stories
  set status = 'rejected',
      rejected_by = auth.uid(),
      rejected_at = now()
  where id = requested_story_id
    and status = 'pending'
    and approved_order_id is null;
  if not found then
    raise exception 'The cutting story was not found or has already been reviewed.';
  end if;
  update public.factory_cutting_requests
  set status = 'pending',
      completed_story_id = null,
      submitted_at = null
  where completed_story_id = requested_story_id
    and status = 'submitted';
end;
$$;

drop function if exists public.update_factory_cutting_progress(uuid, jsonb, jsonb, text, integer, text);
drop function if exists public.update_factory_cutting_progress(uuid, jsonb, jsonb, text, integer, text, uuid, numeric);
drop function if exists public.update_factory_cutting_progress(uuid, jsonb, jsonb, text, integer, text, uuid, numeric, text);
drop function if exists public.update_factory_cutting_progress(uuid, jsonb, jsonb, text, integer, text, uuid, numeric, text, jsonb);
create function public.update_factory_cutting_progress(
  requested_order_id uuid,
  requested_size_data jsonb,
  requested_color_ply_data jsonb,
  requested_fabric text,
  requested_bolt_count integer,
  requested_technical_notes text,
  requested_fabric_id uuid,
  requested_fabric_quantity numeric,
  requested_external_fabric_unit text,
  requested_fabric_lines jsonb
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  normalized_sizes jsonb;
  normalized_colors text;
  calculated_total integer;
  total_plys integer;
  resolved_fabric_name text;
  resolved_fabric_unit text;
begin
  if not public.has_active_factory_role(array['cutting']) then
    raise exception 'Only active cutting supervisors can update cutting progress.';
  end if;
  if requested_order_id is null
     or length(trim(coalesce(requested_fabric, ''))) = 0
     or requested_bolt_count is null or requested_bolt_count < 0
     or (coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
         and (requested_fabric_quantity is null or requested_fabric_quantity <= 0)) then
    raise exception 'A valid order, fabric, and positive fabric quantity are required.';
  end if;
  if coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
     and requested_fabric_id is null
     and coalesce(nullif(trim(requested_external_fabric_unit), ''), '') not in ('متر', 'توب') then
    raise exception 'Choose متر or توب for the external fabric quantity.';
  end if;
  if coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
     and requested_fabric_id is null
     and ((requested_external_fabric_unit = 'توب'
           and (requested_fabric_quantity <> trunc(requested_fabric_quantity)
             or requested_bolt_count::numeric <> requested_fabric_quantity))
       or (requested_external_fabric_unit = 'متر' and requested_bolt_count <> 0)) then
    raise exception 'External cutting quantity and its selected unit do not match.';
  end if;
  if coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
     and requested_fabric_id is not null then
    select unit into resolved_fabric_unit
    from public.factory_fabrics where id = requested_fabric_id
    for update;
    if not found or resolved_fabric_unit not in ('متر', 'توب')
       or (resolved_fabric_unit = 'توب'
           and (requested_fabric_quantity <> trunc(requested_fabric_quantity)
             or requested_bolt_count::numeric <> requested_fabric_quantity))
       or (resolved_fabric_unit = 'متر' and requested_bolt_count <> 0) then
      raise exception 'The cutting quantity must match the stock item measurement unit.';
    end if;
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status in ('مكتمل', 'تم التسليم') then
    raise exception 'This order is not accepting live cutting updates.';
  end if;
  if current_order.status in (
       'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة',
       'جاري التشطيب', 'تم التشطيب', 'جاري المكواة', 'تم الكي',
       'جاري الطباعة', 'تمت الطباعة', 'جاري التكييس', 'تم التكييس',
       'جاري الفرز', 'تم الفرز', 'جاهز للتسليم'
     )
     or exists (
       select 1 from public.production_stages as stage
       where stage.order_id = requested_order_id
         and stage.stage_name = 'sewing'
         and stage.status in ('متاح للخياطة', 'قيد الخياطة', 'قيد التنفيذ', 'مكتمل')
     ) then
    raise exception 'Cutting quantities cannot be changed after the order enters sewing.';
  end if;

  select breakdown.normalized_sizes, breakdown.normalized_colors,
         breakdown.total_pieces, breakdown.total_plys
    into normalized_sizes, normalized_colors, calculated_total, total_plys
  from public.calculate_factory_cutting_breakdown(requested_size_data, requested_color_ply_data) as breakdown;

  if coalesce(jsonb_typeof(requested_fabric_lines), '') = 'array'
     and jsonb_array_length(requested_fabric_lines) > 0 then
    resolved_fabric_name := public.reconcile_factory_cutting_fabric_lines(
      requested_order_id, requested_fabric_lines
    );
  else
    resolved_fabric_name := public.reconcile_factory_fabric_usage(
      requested_order_id, requested_fabric_id, requested_fabric_quantity, requested_fabric
    );
  end if;

  update public.orders
  set colors = coalesce(normalized_colors, ''),
      color_names = coalesce((
        select jsonb_object_agg(upper(trim(color_entry ->> 'color')), trim(color_entry ->> 'name'))
        from jsonb_array_elements(requested_color_ply_data -> 'colors') as color_entry
        where length(trim(coalesce(color_entry ->> 'name', ''))) > 0
      ), '{}'::jsonb),
      sizes = normalized_sizes::text
  where id = requested_order_id;

  update public.production_stages
  set fabric = resolved_fabric_name,
      fabric_id = requested_fabric_id,
      external_fabric_source = case when requested_fabric_id is null then resolved_fabric_name else '' end,
      external_fabric_unit = case when requested_fabric_id is null then coalesce(nullif(trim(requested_external_fabric_unit), ''), 'متر') else '' end,
      fabric_quantity = requested_fabric_quantity,
      fabric_lines = case when coalesce(jsonb_typeof(requested_fabric_lines), '') = 'array'
        then requested_fabric_lines else '[]'::jsonb end,
      bolt_count = requested_bolt_count,
      layer_count = total_plys,
      color_ply_data = requested_color_ply_data,
      technical_notes = coalesce(nullif(trim(requested_technical_notes), ''), technical_notes),
      status = 'قيد الفرش',
      updated_at = now()
  where order_id = requested_order_id
    and stage_name = 'cutting';
  if not found then
    raise exception 'The cutting stage for this order does not exist.';
  end if;

  update public.orders
  set status = 'تم الفرش'
  where id = requested_order_id
    and status not in ('تم القص', 'جاري الخياطة', 'مكتمل', 'جاهز للتسليم', 'تم التسليم');

  return total_plys;
end;
$$;

drop function if exists public.mark_factory_cutting_ready(uuid);
create function public.mark_factory_cutting_ready(requested_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  current_layer_count integer;
  current_cutting_data jsonb;
  current_fabric_lines jsonb;
  current_fabric_id uuid;
  current_fabric_quantity numeric(14, 3);
  current_external_source text;
begin
  if not public.has_active_factory_role(array['cutting']) then
    raise exception 'Only active cutting supervisors can mark a bed ready for cutting.';
  end if;
  if requested_order_id is null then
    raise exception 'A valid factory order is required.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status in ('مكتمل', 'تم التسليم') then
    raise exception 'The active factory order was not found.';
  end if;
  if current_order.status in (
       'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة',
       'جاري التشطيب', 'تم التشطيب', 'جاري المكواة', 'تم الكي',
       'جاري الطباعة', 'تمت الطباعة', 'جاري التكييس', 'تم التكييس',
       'جاري الفرز', 'تم الفرز', 'جاهز للتسليم'
     )
     or exists (
       select 1 from public.production_stages as stage
       where stage.order_id = requested_order_id
         and stage.stage_name = 'sewing'
         and stage.status in ('متاح للخياطة', 'قيد الخياطة', 'قيد التنفيذ', 'مكتمل')
     ) then
    raise exception 'Cutting quantities cannot be changed after the order enters sewing.';
  end if;

  select layer_count, color_ply_data, fabric_lines, fabric_id, fabric_quantity, external_fabric_source
    into current_layer_count, current_cutting_data, current_fabric_lines, current_fabric_id,
         current_fabric_quantity, current_external_source
  from public.production_stages
  where order_id = requested_order_id
    and stage_name = 'cutting'
  for update;
  if not found or current_layer_count < 1 then
    raise exception 'Select at least one size and save a positive color ply before marking the bed ready.';
  end if;
  if coalesce(jsonb_typeof(current_cutting_data -> 'sizes'), '') <> 'array'
     or coalesce(jsonb_typeof(current_cutting_data -> 'colors'), '') <> 'array' then
    raise exception 'Select at least one size and save a positive color ply before marking the bed ready.';
  end if;
  if jsonb_array_length(current_cutting_data -> 'sizes') = 0
     or jsonb_array_length(current_cutting_data -> 'colors') = 0 then
    raise exception 'Select at least one size and save a positive color ply before marking the bed ready.';
  end if;
  if jsonb_array_length(coalesce(current_fabric_lines, '[]'::jsonb)) = 0
     and (coalesce(current_fabric_quantity, 0) <= 0
       or (current_fabric_id is null and length(trim(coalesce(current_external_source, ''))) = 0)) then
    raise exception 'Save at least one valid stock or external fabric line before marking the bed ready.';
  end if;

  update public.production_stages
  set status = 'جاهز للقص',
      updated_at = now()
  where order_id = requested_order_id
    and stage_name = 'cutting';

  update public.orders
  set status = 'جاهز للقص'
  where id = requested_order_id;
end;
$$;

drop function if exists public.finish_factory_cutting(uuid, jsonb, text, text);
drop function if exists public.finish_factory_cutting(uuid, jsonb, text, text, text, integer, integer);
drop function if exists public.finish_factory_cutting(uuid, jsonb, text, text, text, integer, integer, text);
drop function if exists public.finish_factory_cutting(uuid, jsonb, jsonb, text, text, integer, text);
drop function if exists public.finish_factory_cutting(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric);
drop function if exists public.finish_factory_cutting(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text);
drop function if exists public.finish_factory_cutting(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text, text);
drop function if exists public.finish_factory_cutting(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text, text, jsonb);
create function public.finish_factory_cutting(
  requested_order_id uuid,
  requested_size_data jsonb,
  requested_color_ply_data jsonb,
  requested_model_image_url text,
  requested_fabric text,
  requested_bolt_count integer,
  requested_technical_notes text,
  requested_fabric_id uuid,
  requested_fabric_quantity numeric,
  requested_external_fabric_unit text,
  requested_cutter_name text,
  requested_fabric_lines jsonb
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  current_cutting_stage public.production_stages%rowtype;
  normalized_sizes jsonb;
  normalized_colors text;
  cut_total integer;
  total_plys integer;
  resolved_fabric_name text;
  resolved_fabric_unit text;
  has_saved_fabric boolean;
begin
  if not public.has_active_factory_role(array['cutting']) then
    raise exception 'Only active cutting supervisors can finish cutting.';
  end if;
  if requested_order_id is null or requested_size_data is null
     or coalesce(jsonb_typeof(requested_size_data), '') <> 'object'
     or length(trim(coalesce(requested_cutter_name, ''))) > 120 then
    raise exception 'A valid order, cutting breakdown, and cutter name are required.';
  end if;
  if coalesce(jsonb_typeof(requested_color_ply_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'colors'), '') <> 'array'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'sizes'), '') <> 'array'
     or coalesce(requested_color_ply_data ->> 'type', '') not in ('men', 'women', 'children') then
    raise exception 'Select sizes and add at least one color with a positive ply count before finishing.';
  end if;
  if jsonb_array_length(requested_color_ply_data -> 'colors') = 0
     or jsonb_array_length(requested_color_ply_data -> 'sizes') = 0 then
    raise exception 'Select sizes and add at least one color with a positive ply count before finishing.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found or current_order.archived_at is not null
     or current_order.workflow_archived_at is not null
     or current_order.status in ('مكتمل', 'تم التسليم') then
    raise exception 'The active factory order was not found.';
  end if;
  if current_order.status in (
       'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة',
       'جاري التشطيب', 'تم التشطيب', 'جاري المكواة', 'تم الكي',
       'جاري الطباعة', 'تمت الطباعة', 'جاري التكييس', 'تم التكييس',
       'جاري الفرز', 'تم الفرز', 'جاهز للتسليم'
     )
     or exists (
       select 1 from public.production_stages as stage
       where stage.order_id = requested_order_id
         and stage.stage_name = 'sewing'
         and stage.status in ('متاح للخياطة', 'قيد الخياطة', 'قيد التنفيذ', 'مكتمل')
     ) then
    raise exception 'Cutting quantities cannot be changed after the order enters sewing.';
  end if;

  select *
    into current_cutting_stage
  from public.production_stages
  where order_id = requested_order_id
    and stage_name = 'cutting'
  for update;
  if not found then
    raise exception 'Mark the bed ready for cutting before recording its final piece count.';
  end if;
  if current_cutting_stage.status <> 'جاهز للقص'
     and current_order.status <> 'جاهز للقص' then
    raise exception 'Mark the bed ready for cutting before recording its final piece count.';
  end if;
  if current_cutting_stage.status <> 'جاهز للقص' then
    if current_cutting_stage.layer_count < 1
       or coalesce(jsonb_typeof(current_cutting_stage.color_ply_data -> 'sizes'), '') <> 'array'
       or coalesce(jsonb_typeof(current_cutting_stage.color_ply_data -> 'colors'), '') <> 'array' then
      raise exception 'The cutting bed data is incomplete. Save its sizes and color plys before finishing.';
    end if;
    if jsonb_array_length(current_cutting_stage.color_ply_data -> 'sizes') = 0
       or jsonb_array_length(current_cutting_stage.color_ply_data -> 'colors') = 0 then
      raise exception 'The cutting bed data is incomplete. Save its sizes and color plys before finishing.';
    end if;
  end if;

  has_saved_fabric := jsonb_array_length(coalesce(current_cutting_stage.fabric_lines, '[]'::jsonb)) > 0
    or (current_cutting_stage.fabric_quantity > 0 and (
      current_cutting_stage.fabric_id is not null
      or length(trim(coalesce(current_cutting_stage.external_fabric_source, ''))) > 0
    ));
  if has_saved_fabric then
    resolved_fabric_name := coalesce(
      nullif(trim(current_cutting_stage.fabric), ''),
      nullif(trim(current_cutting_stage.external_fabric_source), ''),
      (select fabric.name
       from public.factory_fabrics as fabric
       where fabric.id = current_cutting_stage.fabric_id),
      'قماش مسجل'
    );
  else
    if coalesce(jsonb_typeof(requested_fabric_lines), '') = 'array'
       and jsonb_array_length(requested_fabric_lines) > 0 then
      resolved_fabric_name := public.reconcile_factory_cutting_fabric_lines(
        requested_order_id, requested_fabric_lines
      );
      current_cutting_stage.fabric_lines := requested_fabric_lines;
      current_cutting_stage.fabric_id := nullif(requested_fabric_lines -> 0 ->> 'fabric_id', '')::uuid;
      current_cutting_stage.fabric_quantity := coalesce((requested_fabric_lines -> 0 ->> 'quantity')::numeric, 0);
      current_cutting_stage.bolt_count := case
        when requested_fabric_lines -> 0 ->> 'unit' = 'توب'
          then current_cutting_stage.fabric_quantity::integer
        else 0
      end;
      current_cutting_stage.external_fabric_source := case
        when current_cutting_stage.fabric_id is null
          then coalesce(requested_fabric_lines -> 0 ->> 'source', '')
        else ''
      end;
      current_cutting_stage.external_fabric_unit := case
        when current_cutting_stage.fabric_id is null
          then coalesce(requested_fabric_lines -> 0 ->> 'unit', '')
        else ''
      end;
    elsif length(trim(coalesce(requested_fabric, ''))) = 0
       or requested_bolt_count is null or requested_bolt_count < 0
       or requested_fabric_quantity is null or requested_fabric_quantity <= 0 then
      raise exception 'A valid fabric selection and positive fabric quantity are required because this cutting story has no saved fabric.';
    end if;
    if coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
       and requested_fabric_id is null
       and coalesce(nullif(trim(requested_external_fabric_unit), ''), '') not in ('متر', 'توب') then
      raise exception 'Choose متر or توب for the external fabric quantity.';
    end if;
    if coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
       and requested_fabric_id is null
       and ((requested_external_fabric_unit = 'توب'
             and (requested_fabric_quantity <> trunc(requested_fabric_quantity)
               or requested_bolt_count::numeric <> requested_fabric_quantity))
         or (requested_external_fabric_unit = 'متر' and requested_bolt_count <> 0)) then
      raise exception 'External cutting quantity and its selected unit do not match.';
    end if;
    if coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
       and requested_fabric_id is not null then
      select unit into resolved_fabric_unit
      from public.factory_fabrics where id = requested_fabric_id
      for update;
      if not found or resolved_fabric_unit not in ('متر', 'توب')
         or (resolved_fabric_unit = 'توب'
             and (requested_fabric_quantity <> trunc(requested_fabric_quantity)
               or requested_bolt_count::numeric <> requested_fabric_quantity))
         or (resolved_fabric_unit = 'متر' and requested_bolt_count <> 0) then
        raise exception 'The cutting quantity must match the stock item measurement unit.';
      end if;
    end if;
  end if;

  select breakdown.normalized_sizes, breakdown.normalized_colors,
         breakdown.total_pieces, breakdown.total_plys
    into normalized_sizes, normalized_colors, cut_total, total_plys
  from public.calculate_factory_cutting_breakdown(requested_size_data, requested_color_ply_data) as breakdown;

  if not has_saved_fabric
     and not (coalesce(jsonb_typeof(requested_fabric_lines), '') = 'array'
       and jsonb_array_length(requested_fabric_lines) > 0) then
    resolved_fabric_name := public.reconcile_factory_fabric_usage(
      requested_order_id, requested_fabric_id, requested_fabric_quantity, requested_fabric
    );
    current_cutting_stage.fabric_id := requested_fabric_id;
    current_cutting_stage.fabric_quantity := requested_fabric_quantity;
    current_cutting_stage.bolt_count := requested_bolt_count;
    current_cutting_stage.external_fabric_source := case
      when requested_fabric_id is null then resolved_fabric_name
      else ''
    end;
    current_cutting_stage.external_fabric_unit := case
      when requested_fabric_id is null then coalesce(nullif(trim(requested_external_fabric_unit), ''), 'متر')
      else ''
    end;
  end if;

  update public.orders
  set sizes = normalized_sizes::text,
      colors = normalized_colors,
      original_total_pieces = case
        when original_total_pieces = 0 then cut_total
        else original_total_pieces
      end,
      color_names = coalesce((
        select jsonb_object_agg(upper(trim(color_entry ->> 'color')), trim(color_entry ->> 'name'))
        from jsonb_array_elements(requested_color_ply_data -> 'colors') as color_entry
        where length(trim(coalesce(color_entry ->> 'name', ''))) > 0
      ), '{}'::jsonb),
      model_image_url = coalesce(nullif(trim(requested_model_image_url), ''), model_image_url),
      total_pieces = cut_total,
      status = case
        when current_order.work_stages = array['cutting']::text[] then 'جاهز للتسليم'
        else 'تم القص'
      end
  where id = requested_order_id;

  update public.production_stages
  set target_quantity = cut_total,
      completed_quantity = cut_total,
      fabric = resolved_fabric_name,
      fabric_id = current_cutting_stage.fabric_id,
      external_fabric_source = current_cutting_stage.external_fabric_source,
      external_fabric_unit = current_cutting_stage.external_fabric_unit,
      fabric_quantity = current_cutting_stage.fabric_quantity,
      fabric_lines = current_cutting_stage.fabric_lines,
      bolt_count = current_cutting_stage.bolt_count,
      layer_count = total_plys,
      color_ply_data = requested_color_ply_data,
      technical_notes = coalesce(nullif(trim(requested_technical_notes), ''), current_cutting_stage.technical_notes),
      cutter_name = coalesce(nullif(left(trim(coalesce(requested_cutter_name, '')), 120), ''), current_cutting_stage.cutter_name),
      status = 'مكتمل',
      updated_at = now()
  where order_id = requested_order_id
    and stage_name = 'cutting';

  if current_order.work_stages = array['cutting']::text[] then
    update public.production_stages
    set status = 'جاهز للتسليم',
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = 'delivery';
  end if;

  return cut_total;
end;
$$;

drop function if exists public.admin_update_factory_cutting_details(
  uuid, jsonb, jsonb, text, integer, text, uuid, numeric, text, text
);
drop function if exists public.admin_update_factory_cutting_details(
  uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text, text, jsonb
);

create or replace function public.admin_update_factory_cutting_details(
  requested_order_id uuid,
  requested_size_data jsonb,
  requested_color_ply_data jsonb,
  requested_fabric text,
  requested_fabric_details text,
  requested_bolt_count integer,
  requested_technical_notes text,
  requested_fabric_id uuid,
  requested_fabric_quantity numeric,
  requested_external_fabric_unit text,
  requested_cutter_name text,
  requested_fabric_lines jsonb
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  current_cutting_stage public.production_stages%rowtype;
  normalized_sizes jsonb;
  normalized_colors text;
  calculated_total integer;
  total_plys integer;
  resolved_fabric_name text;
  resolved_fabric_unit text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can edit cutting details.';
  end if;
  if requested_order_id is null
     or requested_size_data is null
     or coalesce(jsonb_typeof(requested_size_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data), '') <> 'object'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'sizes'), '') <> 'array'
     or coalesce(jsonb_typeof(requested_color_ply_data -> 'colors'), '') <> 'array'
     or requested_bolt_count is null or requested_bolt_count < 0
     or (coalesce(jsonb_typeof(requested_fabric_lines), '') <> 'array'
         and (requested_fabric_quantity is null or requested_fabric_quantity <= 0
           or requested_fabric_quantity > 99999999999.999))
     or length(trim(coalesce(requested_fabric_details, ''))) > 240
     or length(trim(coalesce(requested_cutter_name, ''))) > 120
     or length(trim(coalesce(requested_technical_notes, ''))) > 2000 then
    raise exception 'Enter valid cutting sizes, colors, fabric, quantity, and cutter details.';
  end if;
  if jsonb_array_length(requested_color_ply_data -> 'sizes') = 0
     or jsonb_array_length(requested_color_ply_data -> 'colors') = 0 then
    raise exception 'Select at least one size and one color before saving cutting details.';
  end if;

  if coalesce(jsonb_typeof(requested_fabric_lines), '') = 'array'
     and jsonb_array_length(requested_fabric_lines) > 0 then
    null;
  elsif requested_fabric_id is null then
    if length(trim(coalesce(requested_fabric, ''))) not between 1 and 120
       or coalesce(nullif(trim(requested_external_fabric_unit), ''), '') not in ('متر', 'توب')
       or (requested_external_fabric_unit = 'توب'
           and (requested_fabric_quantity <> trunc(requested_fabric_quantity)
             or requested_bolt_count::numeric <> requested_fabric_quantity))
       or (requested_external_fabric_unit = 'متر' and requested_bolt_count <> 0) then
      raise exception 'External fabric quantity and its measurement unit do not match.';
    end if;
  else
    select unit into resolved_fabric_unit
    from public.factory_fabrics
    where id = requested_fabric_id
    for update;
    if not found
       or resolved_fabric_unit not in ('متر', 'توب')
       or (resolved_fabric_unit = 'توب'
           and (requested_fabric_quantity <> trunc(requested_fabric_quantity)
             or requested_bolt_count::numeric <> requested_fabric_quantity))
       or (resolved_fabric_unit = 'متر' and requested_bolt_count <> 0) then
      raise exception 'The selected fabric quantity does not match its stock unit.';
    end if;
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found then
    raise exception 'The factory order for this cutting bed does not exist.';
  end if;
  if current_order.archived_at is null
     and current_order.workflow_archived_at is null
     and current_order.status not in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق') then
    if current_order.status in (
         'في انتظار الخياطة', 'جاري الخياطة', 'تمت الخياطة',
         'جاري التشطيب', 'تم التشطيب', 'جاري المكواة', 'تم الكي',
         'جاري الطباعة', 'تمت الطباعة', 'جاري التكييس', 'تم التكييس',
         'جاري الفرز', 'تم الفرز', 'مكتمل', 'جاهز للتسليم'
       )
       or exists (
         select 1
         from public.production_stages as stage
         where stage.order_id = requested_order_id
           and stage.stage_name = 'sewing'
           and stage.status in ('متاح للخياطة', 'قيد الخياطة', 'قيد التنفيذ', 'مكتمل')
       ) then
      raise exception 'Cutting quantities cannot be changed after the order enters sewing.';
    end if;
  end if;

  select *
    into current_cutting_stage
  from public.production_stages
  where order_id = requested_order_id
    and stage_name = 'cutting'
  for update;
  if not found then
    raise exception 'The cutting stage for this order does not exist.';
  end if;

  select breakdown.normalized_sizes, breakdown.normalized_colors,
         breakdown.total_pieces, breakdown.total_plys
    into normalized_sizes, normalized_colors, calculated_total, total_plys
  from public.calculate_factory_cutting_breakdown(requested_size_data, requested_color_ply_data) as breakdown;
  if calculated_total < greatest(
    current_order.delivered_pieces,
    coalesce((
      select max(stage.completed_quantity)
      from public.production_stages as stage
      where stage.order_id = requested_order_id
        and stage.stage_name <> 'delivery'
    ), 0)
  ) then
    raise exception 'The edited cutting quantity cannot be lower than quantities already completed or delivered.';
  end if;

  if coalesce(jsonb_typeof(requested_fabric_lines), '') = 'array'
     and jsonb_array_length(requested_fabric_lines) > 0 then
    resolved_fabric_name := public.reconcile_factory_cutting_fabric_lines(
      requested_order_id, requested_fabric_lines
    );
  else
    resolved_fabric_name := public.reconcile_factory_fabric_usage(
      requested_order_id, requested_fabric_id, requested_fabric_quantity, requested_fabric
    );
  end if;

  update public.orders
  set colors = coalesce(normalized_colors, ''),
      color_names = coalesce((
        select jsonb_object_agg(upper(trim(color_entry ->> 'color')), trim(color_entry ->> 'name'))
        from jsonb_array_elements(requested_color_ply_data -> 'colors') as color_entry
        where length(trim(coalesce(color_entry ->> 'name', ''))) > 0
      ), '{}'::jsonb),
      sizes = normalized_sizes::text,
      original_total_pieces = case when original_total_pieces = 0 then calculated_total else original_total_pieces end,
      total_pieces = calculated_total
  where id = requested_order_id;

  update public.production_stages
  set target_quantity = calculated_total
  where order_id = requested_order_id;

  update public.production_stages
  set completed_quantity = case
        when current_cutting_stage.status in ('مكتمل', 'تم القص') then calculated_total
        else least(completed_quantity, calculated_total)
      end,
      fabric = resolved_fabric_name,
      fabric_details = trim(coalesce(requested_fabric_details, '')),
      fabric_id = requested_fabric_id,
      external_fabric_source = case when requested_fabric_id is null then trim(requested_fabric) else '' end,
      external_fabric_unit = case when requested_fabric_id is null then trim(requested_external_fabric_unit) else '' end,
      fabric_quantity = requested_fabric_quantity,
      fabric_lines = case when coalesce(jsonb_typeof(requested_fabric_lines), '') = 'array'
        then requested_fabric_lines else '[]'::jsonb end,
      bolt_count = requested_bolt_count,
      layer_count = total_plys,
      color_ply_data = requested_color_ply_data,
      technical_notes = coalesce(nullif(trim(requested_technical_notes), ''), current_cutting_stage.technical_notes),
      cutter_name = coalesce(nullif(left(trim(coalesce(requested_cutter_name, '')), 120), ''), current_cutting_stage.cutter_name),
      updated_at = now()
  where order_id = requested_order_id
    and stage_name = 'cutting';

  return calculated_total;
end;
$$;

create or replace function public.delete_factory_order(requested_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  fabric_reversal record;
  related_order_ids uuid[];
  related_submission_ids uuid[];
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete factory orders.';
  end if;
  if requested_order_id is null then
    raise exception 'A valid factory order is required.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found then
    raise exception 'Factory order not found.';
  end if;

  with recursive related_orders(order_id, path) as (
    select id, array[id]::uuid[]
    from public.orders
    where id = requested_order_id
    union all
    select child.id, related_orders.path || child.id
    from public.orders as child
    join related_orders on child.parent_order_id = related_orders.order_id
    where not child.id = any(related_orders.path)
  )
  select array_agg(order_id order by order_id)
    into related_order_ids
  from related_orders;

  perform 1
  from public.orders
  where id = any(related_order_ids)
  order by id
  for update;

  perform pg_advisory_xact_lock(hashtextextended('factory_model_serial_seq', 0));

  for fabric_reversal in
    select movement.fabric_id,
           sum(case
             when movement.transaction_type in ('withdrawal', 'adjustment_out') then movement.quantity
             when movement.transaction_type in ('receipt', 'return', 'adjustment_in') then -movement.quantity
             else 0
           end) as quantity_delta
    from public.factory_fabric_transactions as movement
    where movement.order_id = any(related_order_ids)
    group by movement.fabric_id
  loop
    if fabric_reversal.quantity_delta <> 0 then
      update public.factory_fabrics
      set quantity_available = quantity_available + fabric_reversal.quantity_delta,
          updated_at = now()
      where id = fabric_reversal.fabric_id
        and quantity_available + fabric_reversal.quantity_delta >= 0;
      if not found then
        raise exception 'The fabric used by this order has since been consumed; reconcile fabric stock before deleting the order.';
      end if;
    end if;
  end loop;

  with recursive related_submissions(submission_id) as (
    select finished_goods.submission_id
    from public.factory_finished_goods as finished_goods
    where finished_goods.order_id = any(related_order_ids)
    union
    select child.id
    from public.factory_worker_production_submissions as child
    join related_submissions on child.parent_submission_id = related_submissions.submission_id
  )
  select array_agg(submission_id)
    into related_submission_ids
  from related_submissions;

  delete from public.factory_finished_goods
  where order_id = any(related_order_ids)
     or submission_id = any(coalesce(related_submission_ids, '{}'::uuid[]));
  delete from public.factory_worker_order_deliveries
  where order_id = any(related_order_ids);
  delete from public.factory_worker_production_submissions
  where id = any(coalesce(related_submission_ids, '{}'::uuid[]));
  delete from public.factory_client_model_requests
  where merged_into_order_id = any(related_order_ids);
  delete from public.factory_cutting_stories
  where source_order_id = any(related_order_ids)
     or approved_order_id = any(related_order_ids)
     or set_order_id = any(related_order_ids);
  delete from public.factory_cutting_request_reservations
  where request_id in (
    select id
    from public.factory_cutting_requests
    where source_order_id = any(related_order_ids)
  );
  delete from public.factory_cutting_requests
  where source_order_id = any(related_order_ids);
  delete from public.factory_fabric_transactions
  where order_id = any(related_order_ids);
  delete from public.factory_cash_transactions
  where order_id = any(related_order_ids);
  delete from public.factory_deliveries
  where order_id = any(related_order_ids);
  delete from public.factory_order_expenses
  where order_id = any(related_order_ids);
  delete from public.factory_notifications
  where target_order_id = any(related_order_ids);
  delete from public.factory_live_signals
  where order_id = any(related_order_ids);
  delete from public.orders
  where id = any(related_order_ids);
  perform public.reconcile_factory_model_serial_sequence();
end;
$$;

create or replace function public.delete_factory_client(requested_client_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  target_client public.factory_clients%rowtype;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete factory client profiles.';
  end if;
  if requested_client_id is null then
    raise exception 'A valid factory client is required.';
  end if;

  select *
    into target_client
  from public.factory_clients
  where id = requested_client_id
  for update;
  if not found then
    raise exception 'Factory client not found.';
  end if;
  if target_client.user_id is not null
     and exists (
       select 1
       from public.users
       where id = target_client.user_id
     ) then
    raise exception 'Delete the linked login account first, then delete the client profile.';
  end if;
  if exists (
    select 1 from public.orders
    where customer_id = requested_client_id
       or (target_client.user_id is not null and client_id = target_client.user_id)
  ) or exists (
    select 1 from public.factory_deliveries
    where customer_id = requested_client_id
  ) or exists (
    select 1 from public.factory_cash_transactions
    where customer_id = requested_client_id
  ) or exists (
    select 1 from public.factory_fabrics
    where customer_id = requested_client_id
  ) or exists (
    select 1
    from public.factory_records
    where payload ->> 'customerId' = requested_client_id::text
       or payload ->> 'customer_id' = requested_client_id::text
       or (
         target_client.user_id is not null
         and owner_id = target_client.user_id
         and collection in ('payments', 'settlements')
       )
  ) then
    raise exception 'Client has linked production, financial, or inventory history; preserve it by keeping this profile.';
  end if;

  delete from public.factory_clients
  where id = requested_client_id;
  if not found then
    raise exception 'Factory client profile was not deleted.';
  end if;
end;
$$;

create or replace function public.save_factory_payment(
  requested_record_id uuid,
  requested_customer_id uuid,
  requested_amount numeric,
  requested_date date,
  requested_method text,
  requested_reference text,
  requested_notes text
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_client public.factory_clients%rowtype;
  saved_record_id uuid := coalesce(requested_record_id, gen_random_uuid());
  existing_record public.factory_records%rowtype;
  payment_payload jsonb;
  normalized_amount numeric(14, 2);
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can record factory payments.';
  end if;
  if requested_customer_id is null
     or requested_amount is null
     or requested_amount <= 0
     or requested_date is null then
    raise exception 'A valid customer, positive amount, and payment date are required.';
  end if;
  normalized_amount := round(requested_amount, 2);
  if normalized_amount <= 0 then
    raise exception 'The payment amount must be at least one piastre.';
  end if;

  select *
    into matched_client
  from public.factory_clients
  where id = requested_customer_id
  for update;
  if not found then
    raise exception 'The selected factory customer does not exist.';
  end if;

  payment_payload := jsonb_build_object(
    'customerId', matched_client.id,
    'clientId', matched_client.user_id,
    'clientName', matched_client.name,
    'amount', normalized_amount,
    'date', requested_date,
    'method', coalesce(nullif(trim(requested_method), ''), 'غير محدد'),
    'reference', coalesce(trim(requested_reference), ''),
    'notes', coalesce(trim(requested_notes), '')
  );

  if requested_record_id is null then
    insert into public.factory_records (id, collection, owner_id, payload, created_at, updated_at)
    values (saved_record_id, 'payments', matched_client.user_id, payment_payload, clock_timestamp(), clock_timestamp());
  else
    select *
      into existing_record
    from public.factory_records
    where id = requested_record_id
      and collection = 'payments'
    for update;
    if not found or existing_record.payload ->> 'customerId' <> matched_client.id::text then
      raise exception 'The selected payment does not belong to this customer.';
    end if;
    if existing_record.payload ->> 'accountVoided' = 'true' then
      raise exception 'Voided payments cannot be edited.';
    end if;
    if matched_client.account_period_started_at is not null
       and existing_record.created_at < matched_client.account_period_started_at then
      raise exception 'Payments in a settled period are read-only.';
    end if;

    update public.factory_records
    set owner_id = matched_client.user_id,
        payload = payment_payload,
        updated_at = now()
    where id = requested_record_id;
  end if;

  return saved_record_id;
end;
$$;

create or replace function public.save_factory_client_account_adjustment(
  requested_customer_id uuid,
  requested_amount numeric,
  requested_reason text,
  requested_notes text default ''
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_client public.factory_clients%rowtype;
  saved_record_id uuid := gen_random_uuid();
  normalized_amount numeric(14, 2);
  normalized_reason text := trim(coalesce(requested_reason, ''));
  normalized_notes text := trim(coalesce(requested_notes, ''));
  adjustment_time timestamptz := clock_timestamp();
  opening_balance numeric(14, 2) := 0;
  delivered_total numeric(14, 2) := 0;
  pending_total numeric(14, 2) := 0;
  client_expenses_total numeric(14, 2) := 0;
  order_paid_total numeric(14, 2) := 0;
  payments_total numeric(14, 2) := 0;
  existing_adjustments_total numeric(14, 2) := 0;
  current_balance numeric(14, 2);
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can adjust factory client accounts.';
  end if;
  if requested_customer_id is null
     or requested_amount is null
     or requested_amount <= 0
     or length(normalized_reason) = 0
     or length(normalized_reason) > 160
     or length(normalized_notes) > 500 then
    raise exception 'A customer, positive amount, reason, and valid notes are required.';
  end if;
  normalized_amount := round(requested_amount, 2);
  if normalized_amount <= 0 then
    raise exception 'The adjustment amount must be at least one piastre.';
  end if;

  select *
    into matched_client
  from public.factory_clients
  where id = requested_customer_id
  for update;
  if not found then
    raise exception 'The selected factory customer does not exist.';
  end if;
  if matched_client.account_period_started_at is not null
     and adjustment_time < matched_client.account_period_started_at then
    raise exception 'The selected account period is already settled.';
  end if;

  select round(coalesce((payload ->> 'balance')::numeric, 0), 2)
    into opening_balance
  from public.factory_records
  where collection = 'settlements'
    and payload ->> 'customerId' = matched_client.id::text
  order by created_at desc
  limit 1;
  opening_balance := coalesce(opening_balance, 0);

  select round(coalesce(sum(total_amount), 0), 2),
         round(coalesce(sum(expected_total_amount), 0), 2),
         round(coalesce(sum(paid_amount), 0), 2)
    into delivered_total, pending_total, order_paid_total
  from public.orders
  where customer_id = matched_client.id
    and archived_at is null;

  select round(coalesce(sum(amount), 0), 2)
    into client_expenses_total
  from public.factory_cash_transactions
  where customer_id = matched_client.id
    and direction = 'expense'
    and (
      matched_client.account_period_started_at is null
      or occurred_at >= matched_client.account_period_started_at
    );
  client_expenses_total := client_expenses_total + coalesce((
    select round(sum(amount), 2)
    from public.factory_account_expenses
    where customer_id = matched_client.id
      and charge_to_customer
      and not cash_withdrawn
      and (
        matched_client.account_period_started_at is null
        or occurred_at >= matched_client.account_period_started_at
      )
  ), 0);

  select coalesce(sum(round((payload ->> 'amount')::numeric, 2)), 0)
    into payments_total
  from public.factory_records
  where collection = 'payments'
    and payload ->> 'customerId' = matched_client.id::text
    and (
      matched_client.account_period_started_at is null
      or created_at >= matched_client.account_period_started_at
    );

  select coalesce(sum(round((payload ->> 'amount')::numeric, 2)), 0)
    into existing_adjustments_total
  from public.factory_records
  where collection = 'account_adjustments'
    and payload ->> 'customerId' = matched_client.id::text
    and (
      matched_client.account_period_started_at is null
      or created_at >= matched_client.account_period_started_at
    );

  current_balance := round(
    opening_balance + delivered_total + pending_total + client_expenses_total
      - order_paid_total - payments_total - existing_adjustments_total,
    2
  );
  if current_balance <= 0 or normalized_amount > current_balance then
    raise exception 'The adjustment cannot exceed the outstanding customer balance.';
  end if;

  insert into public.factory_records (id, collection, owner_id, payload, created_at, updated_at)
  values (
    saved_record_id,
    'account_adjustments',
    matched_client.user_id,
    jsonb_build_object(
      'customerId', matched_client.id,
      'clientName', matched_client.name,
      'amount', normalized_amount,
      'reason', normalized_reason,
      'notes', normalized_notes,
      'date', adjustment_time,
      'category', 'خصم مسموح به'
    ),
    adjustment_time,
    adjustment_time
  );

  return saved_record_id;
end;
$$;

create or replace function public.settle_factory_client_account(
  requested_customer_id uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  matched_client public.factory_clients%rowtype;
  opening_balance numeric(14, 2) := 0;
  opening_pending_balance numeric(14, 2) := 0;
  delivered_total numeric(14, 2) := 0;
  pending_total numeric(14, 2) := 0;
  client_expenses_total numeric(14, 2) := 0;
  order_paid_total numeric(14, 2) := 0;
  payments_total numeric(14, 2) := 0;
  account_adjustments_total numeric(14, 2) := 0;
  closing_balance numeric(14, 2);
  delivered_balance numeric(14, 2);
  pending_balance numeric(14, 2);
  settlement_time timestamptz;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can settle factory client accounts.';
  end if;
  if requested_customer_id is null then
    raise exception 'A customer is required to settle an account.';
  end if;

  select *
    into matched_client
  from public.factory_clients
  where id = requested_customer_id
  for update;
  if not found then
    raise exception 'The selected factory customer does not exist.';
  end if;
  if exists (
    select 1
    from public.orders as factory_order
    where factory_order.customer_id = matched_client.id
      and factory_order.archived_at is null
      and factory_order.status not in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
      and (
        factory_order.total_pieces <= 0
        or coalesce((
          select sum(delivery.quantity)::integer
          from public.factory_deliveries as delivery
          where delivery.order_id = factory_order.id
        ), 0) < factory_order.total_pieces
      )
  ) then
    raise exception 'Client account settlement is blocked while goods remain undelivered.';
  end if;
  settlement_time := clock_timestamp();

  select round(coalesce(nullif(payload ->> 'balance', '')::numeric, 0), 2),
         greatest(
           0,
           round(coalesce(
             nullif(payload ->> 'pendingBalance', '')::numeric,
             coalesce(nullif(payload ->> 'pendingTotal', '')::numeric, 0)
               - least(
                 coalesce(nullif(payload ->> 'pendingTotal', '')::numeric, 0),
                 coalesce(nullif(payload ->> 'orderPaidTotal', '')::numeric, 0)
                   + coalesce(nullif(payload ->> 'paymentsTotal', '')::numeric, 0)
                   + coalesce(nullif(payload ->> 'accountAdjustmentsTotal', '')::numeric, 0)
               ),
             0
           ), 2)
         )
    into opening_balance, opening_pending_balance
  from public.factory_records
  where collection = 'settlements'
    and payload ->> 'customerId' = matched_client.id::text
  order by created_at desc
  limit 1;
  opening_balance := coalesce(opening_balance, 0);
  opening_pending_balance := coalesce(opening_pending_balance, 0);

  select round(coalesce(sum(total_amount), 0), 2),
         round(coalesce(sum(expected_total_amount), 0), 2),
         round(coalesce(sum(paid_amount), 0), 2)
    into delivered_total, pending_total, order_paid_total
  from public.orders
  where customer_id = matched_client.id
    and archived_at is null;

  select round(coalesce(sum(amount), 0), 2)
    into client_expenses_total
  from public.factory_cash_transactions
  where customer_id = matched_client.id
    and direction = 'expense'
    and (
      matched_client.account_period_started_at is null
      or occurred_at >= matched_client.account_period_started_at
    );

  select coalesce(sum(round((payload ->> 'amount')::numeric, 2)), 0)
    into payments_total
  from public.factory_records
  where collection = 'payments'
    and payload ->> 'customerId' = matched_client.id::text
    and (
      matched_client.account_period_started_at is null
      or created_at >= matched_client.account_period_started_at
    );

  select coalesce(sum(round((payload ->> 'amount')::numeric, 2)), 0)
    into account_adjustments_total
  from public.factory_records
  where collection = 'account_adjustments'
    and payload ->> 'customerId' = matched_client.id::text
    and (
      matched_client.account_period_started_at is null
      or created_at >= matched_client.account_period_started_at
    );

  closing_balance := round(
    opening_balance + delivered_total + pending_total + client_expenses_total - order_paid_total - payments_total - account_adjustments_total,
    2
  );
  pending_balance := greatest(
    0,
    round(opening_pending_balance, 2)
  );
  delivered_balance := round(closing_balance - pending_balance, 2);

  update public.orders
  set archived_at = settlement_time
  where customer_id = matched_client.id
    and archived_at is null;

  insert into public.factory_records (collection, owner_id, payload, created_at, updated_at)
  values (
    'settlements',
    matched_client.user_id,
    jsonb_build_object(
      'customerId', matched_client.id,
      'clientName', matched_client.name,
      'openingBalance', opening_balance,
      'deliveredTotal', delivered_total,
      'pendingTotal', pending_total,
      'clientExpensesTotal', client_expenses_total,
      'orderPaidTotal', order_paid_total,
      'paymentsTotal', payments_total,
      'accountAdjustmentsTotal', account_adjustments_total,
      'deliveredBalance', delivered_balance,
      'pendingBalance', pending_balance,
      'balance', closing_balance,
      'date', settlement_time
    ),
    settlement_time,
    settlement_time
  );

  update public.factory_clients
  set account_period_started_at = settlement_time,
      updated_at = now()
  where id = matched_client.id;

  return jsonb_build_object(
    'balance', closing_balance,
    'settledAt', settlement_time
  );
end;
$$;

create or replace function public.ensure_factory_workforce_profile(requested_user_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  staff_account public.users%rowtype;
  existing_profile public.factory_records%rowtype;
  profile_payload jsonb;
  profile_worker_id uuid;
begin
  select *
    into staff_account
  from public.users
  where id = requested_user_id
    and role in ('worker', 'cutting', 'sewing')
    and status in ('active', 'suspended');
  if not found then
    return;
  end if;
  if auth.uid() is not null and not public.is_active_factory_admin() then
    raise exception 'Only active admins can synchronize workforce profiles.';
  end if;

  profile_worker_id := staff_account.id;
  select *
    into existing_profile
  from public.factory_records
  where collection = 'workforce_profiles'
    and (
      payload ->> 'linkedUserId' = staff_account.id::text
      or (
        payload ->> 'workerId' = staff_account.id::text
        and coalesce(nullif(payload ->> 'linkedUserId', ''), staff_account.id::text) = staff_account.id::text
      )
    )
  order by coalesce(payload ->> 'linkedUserId' = staff_account.id::text, false) desc, created_at
  limit 1
  for update;
  if found and nullif(existing_profile.payload ->> 'deletedAt', '') is not null then
    return;
  end if;
  if not found and exists (
    select 1
    from public.factory_records
    where collection = 'workforce_profiles'
      and payload ->> 'workerId' = staff_account.id::text
  ) then
    profile_worker_id := gen_random_uuid();
  end if;

  profile_payload := jsonb_build_object(
    'workerId', coalesce(nullif(existing_profile.payload ->> 'workerId', ''), profile_worker_id::text),
    'linkedUserId', staff_account.id,
    'employeeName', coalesce(nullif(existing_profile.payload ->> 'employeeName', ''), staff_account.name),
    'username', staff_account.username,
    'phone', coalesce(existing_profile.payload ->> 'phone', staff_account.phone, ''),
    'registeredName', coalesce(
      nullif(trim(staff_account.registration_name), ''),
      nullif(existing_profile.payload ->> 'registeredName', ''),
      staff_account.name,
      ''
    ),
    'registeredPhone', coalesce(
      nullif(trim(staff_account.registration_phone), ''),
      nullif(existing_profile.payload ->> 'registeredPhone', ''),
      staff_account.phone,
      ''
    ),
    'roleKey', staff_account.role,
    'jobTitle', coalesce(nullif(existing_profile.payload ->> 'jobTitle', ''), staff_account.job_title, 'عامل إنتاج')
  );

  if existing_profile.id is null then
    insert into public.factory_records (collection, owner_id, payload, created_at, updated_at)
    values ('workforce_profiles', staff_account.id, profile_payload, now(), now());
  else
    update public.factory_records
    set owner_id = staff_account.id,
        payload = existing_profile.payload || profile_payload,
        updated_at = now()
    where id = existing_profile.id;
  end if;
end;
$$;

create or replace function public.sync_factory_workforce_profile_trigger()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.ensure_factory_workforce_profile(new.id);
  return new;
end;
$$;

drop trigger if exists sync_factory_workforce_profile on public.users;
create trigger sync_factory_workforce_profile
  after insert or update of name, username, phone, registration_name, registration_phone, role, status, job_title
  on public.users
  for each row
  execute function public.sync_factory_workforce_profile_trigger();

do $$
declare
  staff_account record;
begin
  for staff_account in
    select id
    from public.users
    where role in ('worker', 'cutting', 'sewing')
      and status in ('active', 'suspended')
  loop
    perform public.ensure_factory_workforce_profile(staff_account.id);
  end loop;
end;
$$;

alter table public.orders enable row level security;
alter table public.production_stages enable row level security;
alter table public.factory_records enable row level security;
alter table public.factory_deliveries enable row level security;
alter table public.factory_worker_order_deliveries enable row level security;
alter table public.factory_fabrics enable row level security;
alter table public.factory_fabric_transactions enable row level security;

drop policy if exists "Factory roles read relevant orders" on public.orders;
create policy "Factory roles read relevant orders"
  on public.orders for select to authenticated
  using (
    public.has_active_factory_role(array['admin', 'cutting', 'sewing'])
    or (
      public.has_active_factory_role(array['client'])
      and (
        client_id = auth.uid()
        or public.owns_factory_client_profile(customer_id)
      )
    )
  );

drop policy if exists "Admins manage orders" on public.orders;
create policy "Admins manage orders"
  on public.orders for all to authenticated
  using (public.is_active_factory_admin())
  with check (public.is_active_factory_admin());

drop policy if exists "Users read relevant production stages" on public.production_stages;
create policy "Users read relevant production stages"
  on public.production_stages for select to authenticated
  using (
    public.is_active_factory_admin()
    or (stage_name = 'cutting' and public.has_active_factory_role(array['cutting']))
    or (
      stage_name = 'cutting'
      and public.has_active_factory_role(array['sewing'])
      and exists (
        select 1
        from public.orders as sewing_order
        where sewing_order.id = production_stages.order_id
          and 'sewing' = any(sewing_order.work_stages)
      )
    )
    or (stage_name = 'sewing' and public.has_active_factory_role(array['sewing']))
    or exists (
      select 1
      from public.orders
      where orders.id = production_stages.order_id
        and (
          orders.client_id = auth.uid()
          or public.owns_factory_client_profile(orders.customer_id)
        )
        and public.has_active_factory_role(array['client'])
    )
    or (worker_id = auth.uid() and public.has_active_factory_role(array['worker']))
  );

drop policy if exists "Supervisors update their production stages" on public.production_stages;
drop policy if exists "Admins and cutters update production stages" on public.production_stages;
create policy "Admins and cutters update production stages"
  on public.production_stages for update to authenticated
  using (
    (
      public.is_active_factory_admin()
      and exists (
        select 1 from public.orders
        where orders.id = production_stages.order_id
          and orders.archived_at is null
          and orders.status not in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
      )
    )
    or (
      stage_name = 'cutting'
      and public.has_active_factory_role(array['cutting'])
      and exists (
        select 1 from public.orders
        where orders.id = production_stages.order_id
          and orders.archived_at is null
          and orders.status not in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
      )
    )
  )
  with check (
    (
      public.is_active_factory_admin()
      and exists (
        select 1 from public.orders
        where orders.id = production_stages.order_id
          and orders.archived_at is null
          and orders.status not in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
      )
    )
    or (
      stage_name = 'cutting'
      and public.has_active_factory_role(array['cutting'])
      and exists (
        select 1 from public.orders
        where orders.id = production_stages.order_id
          and orders.archived_at is null
          and orders.status not in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق')
      )
    )
  );

drop policy if exists "Admins manage factory records" on public.factory_records;
create policy "Admins manage factory records"
  on public.factory_records for all to authenticated
  using (public.is_active_factory_admin())
  with check (public.is_active_factory_admin());

drop policy if exists "Users read their own factory records" on public.factory_records;
create policy "Users read their own factory records"
  on public.factory_records for select to authenticated
  using (
    owner_id = auth.uid()
    and (
      (collection = 'payments' and public.has_active_factory_role(array['client']))
      or (collection = 'settlements' and public.has_active_factory_role(array['client']))
      or (collection = 'leaves' and public.has_active_factory_role(array['worker', 'cutting', 'sewing']))
      or (collection = 'tasks' and public.has_active_factory_role(array['worker']))
      or (collection in ('attendance', 'advances', 'payroll', 'worker_expenses') and public.has_active_factory_role(array['cutting', 'sewing', 'worker']))
      or (collection = 'account_adjustments' and public.has_active_factory_role(array['client']))
      or (collection in ('workforce_profiles', 'workforce_attendance', 'workforce_violations', 'workforce_settlements') and public.has_active_factory_role(array['worker', 'cutting', 'sewing']))
    )
  );

drop policy if exists "Factory staff read workforce settings" on public.factory_records;
create policy "Factory staff read workforce settings"
  on public.factory_records for select to authenticated
  using (
    collection = 'workforce_settings'
    and public.has_active_factory_role(array['worker', 'cutting', 'sewing'])
  );

drop policy if exists "Users read their own factory deliveries" on public.factory_deliveries;
create policy "Users read their own factory deliveries"
  on public.factory_deliveries for select to authenticated
  using (
    public.is_active_factory_admin()
    or exists (
      select 1
      from public.orders
      where orders.id = factory_deliveries.order_id
        and (
          orders.client_id = auth.uid()
          or public.owns_factory_client_profile(orders.customer_id)
        )
        and public.has_active_factory_role(array['client'])
    )
  );

drop policy if exists "Admins and submitting workers read order delivery submissions" on public.factory_worker_order_deliveries;
create policy "Admins and submitting workers read order delivery submissions"
  on public.factory_worker_order_deliveries for select to authenticated
  using (
    public.is_active_factory_admin()
    or (
      worker_id = auth.uid()
      and public.has_active_factory_role(array['worker', 'cutting', 'sewing'])
      and exists (
        select 1 from public.users
        where id = auth.uid() and can_submit_production
      )
    )
  );

drop policy if exists "Factory staff read fabric stock" on public.factory_fabrics;
create policy "Factory staff read fabric stock"
  on public.factory_fabrics for select to authenticated
  using (
    public.is_active_factory_admin()
    or (
      stock_scope = 'incoming'
      and public.has_active_factory_role(array['cutting'])
    )
  );

drop policy if exists "Admins read fabric transactions" on public.factory_fabric_transactions;
create policy "Admins read fabric transactions"
  on public.factory_fabric_transactions for select to authenticated
  using (public.is_active_factory_admin());

drop policy if exists "Cutting supervisors read incoming fabric transactions" on public.factory_fabric_transactions;
create policy "Cutting supervisors read incoming fabric transactions"
  on public.factory_fabric_transactions for select to authenticated
  using (
    public.has_active_factory_role(array['cutting'])
    and exists (
      select 1 from public.factory_fabrics
      where factory_fabrics.id = factory_fabric_transactions.fabric_id
        and factory_fabrics.stock_scope = 'incoming'
    )
  );

drop policy if exists "Admins read authentication events" on public.factory_auth_events;
create policy "Admins read authentication events"
  on public.factory_auth_events for select to authenticated
  using (public.is_active_factory_admin());

drop policy if exists "Factory roles read safe live signals" on public.factory_live_signals;
create policy "Factory roles read safe live signals"
  on public.factory_live_signals for select to authenticated
  using (
    public.has_active_factory_role(array['admin', 'cutting', 'sewing'])
    or (
      client_id = auth.uid()
      and public.has_active_factory_role(array['client'])
    )
    or (
      worker_id = auth.uid()
      and public.has_active_factory_role(array['worker'])
    )
  );

revoke all on public.orders, public.production_stages, public.factory_records, public.factory_deliveries,
  public.factory_fabrics, public.factory_fabric_transactions, public.factory_live_signals,
  public.factory_auth_events from public, anon, authenticated;
alter table public.factory_clients enable row level security;
alter table public.factory_client_model_requests enable row level security;
alter table public.factory_worker_production_submissions enable row level security;
alter table public.factory_finished_goods enable row level security;
drop policy if exists "Admins manage factory clients" on public.factory_clients;
create policy "Admins manage factory clients"
  on public.factory_clients for all to authenticated
  using (public.is_active_factory_admin())
  with check (public.is_active_factory_admin());
revoke all on public.factory_clients from public, anon, authenticated;
grant select on public.factory_clients to authenticated;
grant insert (name, brand_name, code_letter, client_number, phone, cash_phone, instagram, whatsapp, notes) on public.factory_clients to authenticated;
grant update (name, brand_name, code_letter, client_number, phone, cash_phone, instagram, whatsapp, notes, updated_at) on public.factory_clients to authenticated;
revoke all on public.factory_client_model_requests from public, anon, authenticated;
grant select on public.factory_client_model_requests to authenticated;
drop policy if exists "Admins and clients read client model requests" on public.factory_client_model_requests;
create policy "Admins and clients read client model requests"
  on public.factory_client_model_requests for select to authenticated
  using (
    public.is_active_factory_admin()
    or (
      public.has_active_factory_role(array['client'])
      and (
        user_id = auth.uid()
        or public.owns_factory_client_profile(client_id)
      )
    )
  );
drop policy if exists "Admins manage worker production submissions" on public.factory_worker_production_submissions;
create policy "Admins manage worker production submissions"
  on public.factory_worker_production_submissions for all to authenticated
  using (public.is_active_factory_admin())
  with check (public.is_active_factory_admin());
drop policy if exists "Workers read own production submissions" on public.factory_worker_production_submissions;
create policy "Workers read own production submissions"
  on public.factory_worker_production_submissions for select to authenticated
  using (worker_id = auth.uid() and public.has_active_factory_role(array['worker', 'cutting', 'sewing']));
drop policy if exists "Permitted workers submit own production" on public.factory_worker_production_submissions;
create policy "Permitted workers submit own production"
  on public.factory_worker_production_submissions for insert to authenticated
  with check (
    worker_id = auth.uid()
    and status = 'pending'
    and public.factory_production_colors_match_quantity(colors, quantity)
    and image_path is not null
    and image_path like ('worker-submissions/' || auth.uid()::text || '/%')
    and (
      parent_submission_id is null
      or exists (
        select 1 from public.factory_worker_production_submissions parent
        where parent.id = factory_worker_production_submissions.parent_submission_id
          and parent.worker_id = auth.uid()
      )
    )
    and exists (
      select 1 from public.users
      where id = auth.uid()
        and role in ('worker', 'cutting', 'sewing')
        and status = 'active'
        and can_submit_production
        and name = factory_worker_production_submissions.worker_name
        and job_title = factory_worker_production_submissions.job_title
    )
  );
drop policy if exists "Permitted workers update own pending production" on public.factory_worker_production_submissions;
create policy "Permitted workers update own pending production"
  on public.factory_worker_production_submissions for update to authenticated
  using (
    worker_id = auth.uid()
    and status = 'pending'
    and public.factory_production_colors_match_quantity(colors, quantity)
    and image_path is not null
    and image_path like ('worker-submissions/' || auth.uid()::text || '/%')
    and exists (
      select 1 from public.users
      where id = auth.uid()
        and role in ('worker', 'cutting', 'sewing')
        and status = 'active'
        and can_submit_production
        and name = factory_worker_production_submissions.worker_name
        and job_title = factory_worker_production_submissions.job_title
    )
  )
  with check (
    worker_id = auth.uid()
    and status = 'pending'
    and public.factory_production_colors_match_quantity(colors, quantity)
    and image_path is not null
    and image_path like ('worker-submissions/' || auth.uid()::text || '/%')
    and (
      parent_submission_id is null
      or exists (
        select 1 from public.factory_worker_production_submissions parent
        where parent.id = factory_worker_production_submissions.parent_submission_id
          and parent.worker_id = auth.uid()
      )
    )
    and exists (
      select 1 from public.users
      where id = auth.uid()
        and role in ('worker', 'cutting', 'sewing')
        and status = 'active'
        and can_submit_production
        and name = factory_worker_production_submissions.worker_name
        and job_title = factory_worker_production_submissions.job_title
    )
  );
revoke all on public.factory_worker_production_submissions from public, anon, authenticated;
grant select, insert, update, delete on public.factory_worker_production_submissions to authenticated;
drop policy if exists "Admins manage factory finished goods" on public.factory_finished_goods;
create policy "Admins manage factory finished goods"
  on public.factory_finished_goods for all to authenticated
  using (public.is_active_factory_admin())
  with check (public.is_active_factory_admin());
drop policy if exists "Clients read their own finished goods" on public.factory_finished_goods;
create policy "Clients read their own finished goods"
  on public.factory_finished_goods for select to authenticated
  using (
    public.has_active_factory_role(array['client'])
    and public.owns_factory_client_profile(customer_id)
  );
revoke all on public.factory_finished_goods from public, anon, authenticated;
grant select on public.factory_finished_goods to authenticated;
alter table public.factory_cash_transactions enable row level security;
revoke all on public.factory_cash_transactions from public, anon, authenticated;
alter table public.factory_brand_accounts enable row level security;
alter table public.factory_brand_models enable row level security;
alter table public.factory_brand_model_components enable row level security;
alter table public.factory_brand_inventory_items enable row level security;
alter table public.factory_brand_model_materials enable row level security;
alter table public.factory_brand_cash_transactions enable row level security;
alter table public.factory_brand_inventory_transactions enable row level security;
alter table public.factory_brand_sewing_transfers enable row level security;
alter table public.factory_brand_cutting_records enable row level security;
alter table public.factory_brand_work_assignments enable row level security;
alter table public.factory_brand_work_payments enable row level security;
alter table public.factory_brand_fabric_purchases enable row level security;
alter table public.factory_brand_fabric_purchase_items enable row level security;
alter table public.factory_brand_fabric_supplier_payments enable row level security;
alter table public.factory_brand_fabric_suppliers enable row level security;
revoke all on public.factory_brand_accounts, public.factory_brand_models,
  public.factory_brand_model_components, public.factory_brand_inventory_items, public.factory_brand_model_materials,
  public.factory_brand_cash_transactions, public.factory_brand_inventory_transactions,
  public.factory_brand_sewing_transfers, public.factory_brand_cutting_records,
  public.factory_brand_work_assignments, public.factory_brand_work_payments,
  public.factory_brand_fabric_purchases, public.factory_brand_fabric_purchase_items,
  public.factory_brand_fabric_supplier_payments,
  public.factory_brand_fabric_suppliers
  from public, anon, authenticated;
drop policy if exists "Admins read brand models" on public.factory_brand_models;
create policy "Admins read brand models" on public.factory_brand_models
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand model components" on public.factory_brand_model_components;
create policy "Admins read brand model components" on public.factory_brand_model_components
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand inventory" on public.factory_brand_inventory_items;
create policy "Admins read brand inventory" on public.factory_brand_inventory_items
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand model materials" on public.factory_brand_model_materials;
create policy "Admins read brand model materials" on public.factory_brand_model_materials
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand cash ledger" on public.factory_brand_cash_transactions;
create policy "Admins read brand cash ledger" on public.factory_brand_cash_transactions
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand inventory transactions" on public.factory_brand_inventory_transactions;
create policy "Admins read brand inventory transactions" on public.factory_brand_inventory_transactions
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand sewing transfers" on public.factory_brand_sewing_transfers;
create policy "Admins read brand sewing transfers" on public.factory_brand_sewing_transfers
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand cutting records" on public.factory_brand_cutting_records;
create policy "Admins read brand cutting records" on public.factory_brand_cutting_records
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand work assignments" on public.factory_brand_work_assignments;
create policy "Admins read brand work assignments" on public.factory_brand_work_assignments
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand work payments" on public.factory_brand_work_payments;
create policy "Admins read brand work payments" on public.factory_brand_work_payments
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand fabric purchases" on public.factory_brand_fabric_purchases;
create policy "Admins read brand fabric purchases" on public.factory_brand_fabric_purchases
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand fabric purchase items" on public.factory_brand_fabric_purchase_items;
create policy "Admins read brand fabric purchase items" on public.factory_brand_fabric_purchase_items
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand fabric supplier payments" on public.factory_brand_fabric_supplier_payments;
create policy "Admins read brand fabric supplier payments" on public.factory_brand_fabric_supplier_payments
  for select to authenticated using (public.is_active_factory_admin());
drop policy if exists "Admins read brand fabric suppliers" on public.factory_brand_fabric_suppliers;
create policy "Admins read brand fabric suppliers" on public.factory_brand_fabric_suppliers
  for select to authenticated using (public.is_active_factory_admin());
grant select on public.factory_brand_models, public.factory_brand_model_components, public.factory_brand_inventory_items,
  public.factory_brand_model_materials, public.factory_brand_cash_transactions,
  public.factory_brand_inventory_transactions, public.factory_brand_sewing_transfers,
  public.factory_brand_cutting_records, public.factory_brand_work_assignments,
  public.factory_brand_work_payments, public.factory_brand_fabric_purchases,
  public.factory_brand_fabric_purchase_items,
  public.factory_brand_fabric_supplier_payments, public.factory_brand_fabric_suppliers
  to authenticated;
drop policy if exists "Admins read factory cash transactions" on public.factory_cash_transactions;
create policy "Admins read factory cash transactions"
  on public.factory_cash_transactions for select to authenticated
  using (public.is_active_factory_admin());
grant select on public.factory_cash_transactions to authenticated;
alter table public.factory_account_expenses enable row level security;
revoke all on public.factory_account_expenses from public, anon, authenticated;
drop policy if exists "Admins read factory account expenses" on public.factory_account_expenses;
create policy "Admins read factory account expenses"
  on public.factory_account_expenses for select to authenticated
  using (public.is_active_factory_admin());
drop policy if exists "Clients read charged account expenses" on public.factory_account_expenses;
create policy "Clients read charged account expenses"
  on public.factory_account_expenses for select to authenticated
  using (
    charge_to_customer
    and public.has_active_factory_role(array['client'])
    and public.owns_factory_client_profile(customer_id)
  );
grant select on public.factory_account_expenses to authenticated;
alter table public.factory_order_expenses enable row level security;
revoke all on public.factory_order_expenses from public, anon, authenticated;
drop policy if exists "Admins read factory order expenses" on public.factory_order_expenses;
create policy "Admins read factory order expenses"
  on public.factory_order_expenses for select to authenticated
  using (public.is_active_factory_admin());
grant select on public.factory_order_expenses to authenticated;
grant select (id, client_id, customer_id, model_name, model_number, factory_model_code, client_model_code, model_type, cutting_mode, component_quantities, component_cutting_data, sewing_component_quantities, sewing_component_in_progress, production_type, work_stages, colors, color_names, color_size_distribution, sizes, original_total_pieces, total_pieces, delivered_pieces, archived_at, workflow_archived_at, status, priority, created_at)
  on public.orders to authenticated;
grant select (sender_name) on public.orders to authenticated;
grant select (model_image_url, model_image_url_2) on public.orders to authenticated;
grant select on public.production_stages to authenticated;
grant select, insert, update, delete on public.factory_records to authenticated;
grant select on public.factory_deliveries to authenticated;
revoke all on public.factory_worker_order_deliveries from public, anon, authenticated;
grant select on public.factory_worker_order_deliveries to authenticated;
grant select on public.factory_fabrics to authenticated;
grant select on public.factory_fabric_transactions to authenticated;
revoke all on public.factory_cutting_request_reservations from public, anon, authenticated;
grant select on public.factory_cutting_request_reservations to authenticated;
revoke all on public.factory_cutting_stories from public, anon, authenticated;
grant select on public.factory_cutting_stories to authenticated;
grant select on public.factory_cutting_requests to authenticated;
grant select on public.factory_model_catalog to authenticated;
grant select on public.factory_live_signals to authenticated;
grant select on public.factory_auth_events to authenticated;
grant update (completed_quantity, status, updated_at) on public.production_stages to authenticated;
revoke all on function public.has_active_factory_role(text[]) from public, anon, authenticated;
create or replace function public.delete_factory_payment(requested_record_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete factory payments.';
  end if;
  if requested_record_id is null then
    raise exception 'A valid payment record is required.';
  end if;

  update public.factory_records
  set payload = payload || jsonb_build_object(
        'accountVoided', true,
        'accountVoidedAt', clock_timestamp(),
        'accountVoidedBy', auth.uid()
      ),
      updated_at = clock_timestamp()
  where id = requested_record_id
    and collection = 'payments'
    and coalesce(payload ->> 'accountVoided', 'false') <> 'true';
  if not found then
    raise exception 'Payment record not found.';
  end if;
end;
$$;

create or replace function public.delete_factory_cash_transaction(requested_transaction_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  transaction_customer_id uuid;
  transaction_order_id uuid;
  transaction_time timestamptz;
  period_start timestamptz;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete cash transactions.';
  end if;
  if requested_transaction_id is null then
    raise exception 'A valid cash transaction is required.';
  end if;

  select customer_id, order_id, occurred_at
    into transaction_customer_id, transaction_order_id, transaction_time
  from public.factory_cash_transactions
  where id = requested_transaction_id
  for update;
  if not found then
    raise exception 'Cash transaction not found.';
  end if;
  if transaction_order_id is not null then
    raise exception 'Order operating expenses must be changed from the order editor.';
  end if;
  if transaction_customer_id is not null then
    select account_period_started_at
      into period_start
    from public.factory_clients
    where id = transaction_customer_id;
    if period_start is not null and transaction_time < period_start then
      raise exception 'Cash transactions in a settled client period are immutable.';
    end if;
  end if;
  delete from public.factory_cash_transactions where id = requested_transaction_id;
end;
$$;

create or replace function public.delete_factory_fabric_transaction(requested_transaction_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  movement public.factory_fabric_transactions%rowtype;
  stock_item public.factory_fabrics%rowtype;
  stock_delta numeric(14, 3);
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can delete fabric transactions.';
  end if;
  if requested_transaction_id is null then
    raise exception 'A valid fabric transaction is required.';
  end if;

  select * into movement
  from public.factory_fabric_transactions
  where id = requested_transaction_id
  for update;
  if not found then
    raise exception 'Fabric transaction not found.';
  end if;
  if movement.order_id is not null then
    raise exception 'Fabric transactions linked to a cutting order cannot be deleted.';
  end if;

  select * into stock_item
  from public.factory_fabrics
  where id = movement.fabric_id
  for update;
  if not found then
    raise exception 'The related fabric stock item no longer exists.';
  end if;

  stock_delta := case
    when movement.transaction_type in ('receipt', 'return', 'adjustment_in') then -movement.quantity
    when movement.transaction_type in ('withdrawal', 'adjustment_out') then movement.quantity
    else null
  end;
  if stock_delta is null or stock_item.quantity_available + stock_delta < 0 then
    raise exception 'Deleting this transaction would make fabric stock invalid.';
  end if;

  update public.factory_fabrics
  set quantity_available = quantity_available + stock_delta,
      updated_at = now()
  where id = stock_item.id;
  delete from public.factory_fabric_transactions where id = movement.id;
end;
$$;

create or replace function public.update_factory_sewing_details(
  requested_order_id uuid,
  requested_target_quantity integer,
  requested_technical_notes text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  current_stage public.production_stages%rowtype;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can update sewing details.';
  end if;
  if requested_order_id is null
     or requested_target_quantity is null
     or requested_target_quantity < 0
     or length(coalesce(requested_technical_notes, '')) > 2000 then
    raise exception 'A valid sewing order, non-negative target quantity, and notes up to 2000 characters are required.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found
     or current_order.archived_at is not null
     or current_order.status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق') then
    raise exception 'The active factory order was not found.';
  end if;

  select *
    into current_stage
  from public.production_stages
  where order_id = requested_order_id
    and stage_name = 'sewing'
  for update;
  if not found
     or current_stage.status not in ('متاح للخياطة', 'قيد الخياطة', 'قيد التنفيذ') then
    raise exception 'Only an available or active sewing stage can be edited.';
  end if;
  if requested_target_quantity is distinct from current_stage.target_quantity then
    raise exception 'The sewing quantity is fixed once the order is available for sewing.';
  end if;
  if requested_target_quantity < current_stage.completed_quantity then
    raise exception 'The sewing target quantity cannot be less than the completed quantity.';
  end if;

  update public.production_stages
  set target_quantity = requested_target_quantity,
      technical_notes = trim(coalesce(requested_technical_notes, '')),
      updated_at = now()
  where id = current_stage.id;
end;
$$;

create or replace function public.transition_factory_sewing_stage(
  requested_order_id uuid,
  requested_action text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  current_order public.orders%rowtype;
  current_cutting_stage public.production_stages%rowtype;
  current_sewing_stage public.production_stages%rowtype;
  next_stage_name text;
  sewing_component text;
  sewing_component_quantity integer;
  updated_sewing_component_quantities jsonb;
  tshirt_quantity integer;
  pants_quantity integer;
  tshirt_sewn integer;
  pants_sewn integer;
begin
  if requested_order_id is null
     or requested_action is null
     or requested_action not in ('make_available', 'start', 'finish') then
    raise exception 'A valid order and sewing action are required.';
  end if;
  if requested_action = 'make_available'
     and not public.is_active_factory_admin() then
    raise exception 'Only active admins can make sewing orders available.';
  elsif requested_action = 'start'
     and not public.is_active_factory_admin()
     and not public.has_active_factory_role(array['sewing']) then
    raise exception 'Only active admins or sewing supervisors can start sewing.';
  elsif requested_action = 'finish'
     and not public.is_active_factory_admin()
     and not public.has_active_factory_role(array['sewing']) then
    raise exception 'Only active admins or sewing supervisors can finish sewing.';
  end if;

  select *
    into current_order
  from public.orders
  where id = requested_order_id
  for update;
  if not found then
    raise exception 'The factory order was not found.';
  end if;
  if current_order.archived_at is not null then
    raise exception 'The factory order is archived.';
  end if;
  if current_order.status in ('تم التسليم', 'تم التسليم بالكامل', 'تم التسليم والإغلاق') then
    raise exception 'The factory order is already delivered.';
  end if;
  if requested_action = 'make_available' and public.is_active_factory_admin() then
    if not coalesce('sewing' = any(current_order.work_stages), false) then
      update public.orders
      set work_stages = array_append(work_stages, 'sewing')
      where id = requested_order_id;
      current_order.work_stages := array_append(current_order.work_stages, 'sewing');
    end if;
    if not exists (
      select 1
      from public.production_stages
      where order_id = requested_order_id
        and stage_name = 'sewing'
    ) then
      insert into public.production_stages (order_id, stage_name, target_quantity, status)
      values (requested_order_id, 'sewing', current_order.total_pieces, 'معلق');
    end if;
  end if;
  if not coalesce('sewing' = any(current_order.work_stages), false) then
    raise exception 'This order does not include a sewing stage.';
  end if;

  select *
    into current_sewing_stage
  from public.production_stages
  where order_id = requested_order_id
    and stage_name = 'sewing'
  for update;
  if not found then
    raise exception 'The sewing stage for this order was not found.';
  end if;

  if requested_action = 'make_available' then
    select *
      into current_cutting_stage
    from public.production_stages
    where order_id = requested_order_id
      and stage_name in ('cutting', 'قص', 'تقطيع')
      and status in ('مكتمل', 'تم القص')
    for update;
    if not found and not (
      current_order.production_type = 'ready_sewing'
      and not coalesce('cutting' = any(current_order.work_stages), false)
      and not exists (
        select 1
        from public.production_stages
        where order_id = requested_order_id
          and stage_name in ('cutting', 'قص', 'تقطيع')
      )
    ) then
      raise exception 'Finish cutting before making this order available for sewing.';
    end if;
    if current_sewing_stage.status in ('متاح للخياطة', 'قيد الخياطة')
       or current_order.status in ('تمت الخياطة', 'جاهز للتسليم', 'تم التسليم') then
      raise exception 'This order has already entered or completed sewing.';
    end if;

    if current_order.model_type = 'set' and current_order.cutting_mode = 'separate' then
      tshirt_quantity := greatest(coalesce((current_order.component_quantities ->> 'tshirt')::integer, 0), 0);
      pants_quantity := greatest(coalesce((current_order.component_quantities ->> 'pants')::integer, 0), 0);
      updated_sewing_component_quantities := coalesce(current_order.sewing_component_quantities, '{"tshirt":0,"pants":0}'::jsonb);
      tshirt_sewn := greatest(coalesce((updated_sewing_component_quantities ->> 'tshirt')::integer, 0), 0);
      pants_sewn := greatest(coalesce((updated_sewing_component_quantities ->> 'pants')::integer, 0), 0);
      if tshirt_quantity > tshirt_sewn then
        sewing_component := 'tshirt';
        sewing_component_quantity := tshirt_quantity - tshirt_sewn;
      elsif pants_quantity > pants_sewn then
        sewing_component := 'pants';
        sewing_component_quantity := pants_quantity - pants_sewn;
      else
        raise exception 'No cut set component remains to be sewn.';
      end if;
      update public.orders
      set sewing_component_in_progress = sewing_component
      where id = requested_order_id;
    else
      sewing_component_quantity := current_sewing_stage.target_quantity;
    end if;

    update public.production_stages
    set status = 'متاح للخياطة',
        target_quantity = sewing_component_quantity,
        completed_quantity = 0,
        updated_at = now()
    where id = current_sewing_stage.id;
    update public.orders
    set status = 'في انتظار الخياطة'
    where id = requested_order_id;
    return;
  end if;

  if requested_action = 'start' then
    if current_sewing_stage.status <> 'متاح للخياطة' then
      raise exception 'Only an available sewing order can be started.';
    end if;
    update public.production_stages
    set status = 'قيد الخياطة',
        updated_at = now()
    where id = current_sewing_stage.id;
    update public.orders
    set status = 'جاري الخياطة'
    where id = requested_order_id;
    return;
  end if;

  if current_sewing_stage.status not in ('قيد الخياطة', 'قيد التنفيذ', 'جاري الخياطة', 'في الخياطة') then
    raise exception 'Only a sewing order in progress can be completed.';
  end if;

  if current_order.model_type = 'set' and current_order.cutting_mode = 'separate' then
    sewing_component := current_order.sewing_component_in_progress;
    if sewing_component is null then
      tshirt_quantity := greatest(coalesce((current_order.component_quantities ->> 'tshirt')::integer, 0), 0);
      pants_quantity := greatest(coalesce((current_order.component_quantities ->> 'pants')::integer, 0), 0);
      if (tshirt_quantity > 0) <> (pants_quantity > 0) then
        sewing_component := case when tshirt_quantity > 0 then 'tshirt' else 'pants' end;
      else
        raise exception 'The sewing component for this separate-cut set is missing.';
      end if;
    end if;
    if sewing_component not in ('tshirt', 'pants') then
      raise exception 'The sewing component for this separate-cut set is invalid.';
    end if;
    updated_sewing_component_quantities := coalesce(current_order.sewing_component_quantities, '{"tshirt":0,"pants":0}'::jsonb);
    if sewing_component = 'tshirt' then
      updated_sewing_component_quantities := jsonb_set(
        updated_sewing_component_quantities,
        '{tshirt}',
        to_jsonb(greatest(coalesce((updated_sewing_component_quantities ->> 'tshirt')::integer, 0), 0)
          + current_sewing_stage.target_quantity)
      );
    else
      updated_sewing_component_quantities := jsonb_set(
        updated_sewing_component_quantities,
        '{pants}',
        to_jsonb(greatest(coalesce((updated_sewing_component_quantities ->> 'pants')::integer, 0), 0)
          + current_sewing_stage.target_quantity)
      );
    end if;
    update public.orders
    set sewing_component_quantities = updated_sewing_component_quantities,
        sewing_component_in_progress = null
    where id = requested_order_id;
  end if;

  select selected_stage.stage_name
    into next_stage_name
  from unnest(current_order.work_stages) with ordinality as selected_stage(stage_name, stage_position)
  where selected_stage.stage_name in ('finishing', 'ironing', 'printing', 'packaging', 'sorting')
    and exists (
      select 1
      from public.production_stages as extra_stage
      where extra_stage.order_id = requested_order_id
        and extra_stage.stage_name = selected_stage.stage_name
        and extra_stage.status <> 'مكتمل'
    )
  order by selected_stage.stage_position
  limit 1;

  update public.production_stages
  set status = 'مكتمل',
      completed_quantity = target_quantity,
      updated_at = now()
  where id = current_sewing_stage.id;

  if current_order.model_type = 'set' and current_order.cutting_mode = 'separate' then
    tshirt_quantity := greatest(coalesce((current_order.component_quantities ->> 'tshirt')::integer, 0), 0);
    pants_quantity := greatest(coalesce((current_order.component_quantities ->> 'pants')::integer, 0), 0);
    tshirt_sewn := greatest(coalesce((updated_sewing_component_quantities ->> 'tshirt')::integer, 0), 0);
    pants_sewn := greatest(coalesce((updated_sewing_component_quantities ->> 'pants')::integer, 0), 0);
    if (tshirt_quantity > 0) <> (pants_quantity > 0)
       and tshirt_quantity <= tshirt_sewn
       and pants_quantity <= pants_sewn then
      update public.orders
      set status = 'في انتظار استكمال القص',
          sewing_component_in_progress = null
      where id = requested_order_id;
      return;
    end if;
    if tshirt_quantity > tshirt_sewn then
      sewing_component := 'tshirt';
      sewing_component_quantity := tshirt_quantity - tshirt_sewn;
    elsif pants_quantity > pants_sewn then
      sewing_component := 'pants';
      sewing_component_quantity := pants_quantity - pants_sewn;
    else
      sewing_component := null;
      sewing_component_quantity := 0;
    end if;
    if sewing_component is not null then
      update public.orders
      set sewing_component_in_progress = sewing_component,
          status = case
            when greatest(tshirt_quantity, pants_quantity) > 0
              and (tshirt_quantity = 0 or pants_quantity = 0)
              then 'في انتظار استكمال القص'
            else 'في انتظار الخياطة'
          end
      where id = requested_order_id;
      if tshirt_quantity > tshirt_sewn or pants_quantity > pants_sewn then
        update public.production_stages
        set status = case
              when sewing_component = 'tshirt' and tshirt_quantity > 0
                or sewing_component = 'pants' and pants_quantity > 0
                then 'متاح للخياطة'
              else 'مكتمل'
            end,
            target_quantity = sewing_component_quantity,
            completed_quantity = case
              when (sewing_component = 'tshirt' and tshirt_quantity > 0)
                or (sewing_component = 'pants' and pants_quantity > 0)
                then 0
              else target_quantity
            end,
            updated_at = now()
        where id = current_sewing_stage.id;
        if (sewing_component = 'tshirt' and tshirt_quantity > 0)
           or (sewing_component = 'pants' and pants_quantity > 0) then
          return;
        end if;
      end if;
    end if;
  end if;

  if next_stage_name is not null then
    update public.production_stages
    set status = 'قيد التنفيذ',
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = next_stage_name;
    if not found then
      raise exception 'The next production stage for this order was not found.';
    end if;
    update public.orders
    set status = case next_stage_name
      when 'finishing' then 'جاري التشطيب'
      when 'ironing' then 'جاري المكواة'
      when 'printing' then 'جاري الطباعة'
      when 'packaging' then 'جاري التكييس'
      when 'sorting' then 'جاري الفرز'
    end
    where id = requested_order_id;
  else
    update public.orders
    set status = 'جاهز للتسليم'
    where id = requested_order_id;
    update public.production_stages
    set status = 'جاهز للتسليم',
        updated_at = now()
    where order_id = requested_order_id
      and stage_name = 'delivery';
  end if;
end;
$$;

drop function if exists public.confirm_factory_worker_production(uuid, text, integer, jsonb, uuid, uuid);

create or replace function public.confirm_factory_worker_production(
  requested_submission_id uuid,
  requested_model_name text,
  requested_model_number text,
  requested_quantity integer,
  requested_colors jsonb,
  requested_customer_id uuid,
  requested_order_id uuid
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  current_submission public.factory_worker_production_submissions%rowtype;
  linked_order_customer uuid;
  finished_goods_id uuid;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can confirm worker production.';
  end if;
  if length(trim(coalesce(requested_model_name, ''))) not between 1 and 160
     or length(coalesce(requested_model_number, '')) > 120
     or requested_quantity is null
     or requested_quantity < 1
     or not public.factory_production_colors_match_quantity(requested_colors, requested_quantity) then
    raise exception 'Enter valid production model, quantity, and colors.';
  end if;

  select *
    into current_submission
  from public.factory_worker_production_submissions
  where id = requested_submission_id
  for update;
  if not found or current_submission.status <> 'pending' then
    raise exception 'The worker production submission is not pending review.';
  end if;
  if not exists (
    select 1 from public.factory_clients where id = requested_customer_id
  ) then
    raise exception 'Choose a valid customer for the finished goods.';
  end if;

  if requested_order_id is not null then
    select customer_id
      into linked_order_customer
    from public.orders
    where id = requested_order_id;
    if not found or linked_order_customer is distinct from requested_customer_id then
      raise exception 'The selected order does not belong to the selected customer.';
    end if;
  end if;

  insert into public.factory_finished_goods (
    submission_id, order_id, customer_id, model_name, model_number, quantity,
    colors, image_path, worker_name, confirmed_by
  )
  values (
    current_submission.id, requested_order_id, requested_customer_id,
    trim(requested_model_name), coalesce(requested_model_number, ''), requested_quantity, requested_colors,
    current_submission.image_path, current_submission.worker_name, auth.uid()
  )
  returning id into finished_goods_id;

  update public.factory_worker_production_submissions
  set status = 'confirmed',
      model_name = trim(requested_model_name),
      model_number = coalesce(requested_model_number, ''),
      quantity = requested_quantity,
      colors = requested_colors,
      updated_at = now()
  where id = current_submission.id;
  return finished_goods_id;
end;
$$;

revoke all on function public.delete_factory_payment(uuid) from public, anon, authenticated;
grant execute on function public.delete_factory_payment(uuid) to authenticated;
revoke all on function public.delete_factory_cash_transaction(uuid) from public, anon, authenticated;
grant execute on function public.delete_factory_cash_transaction(uuid) to authenticated;
revoke all on function public.update_factory_cash_transaction(uuid, text, text, text, numeric, text, timestamptz) from public, anon, authenticated;
grant execute on function public.update_factory_cash_transaction(uuid, text, text, text, numeric, text, timestamptz) to authenticated;
revoke all on function public.delete_factory_fabric_transaction(uuid) from public, anon, authenticated;
grant execute on function public.delete_factory_fabric_transaction(uuid) to authenticated;
revoke all on function public.transition_factory_sewing_stage(uuid, text) from public, anon, authenticated;
grant execute on function public.transition_factory_sewing_stage(uuid, text) to authenticated;
revoke all on function public.confirm_factory_worker_production(uuid, text, text, integer, jsonb, uuid, uuid) from public, anon, authenticated;
grant execute on function public.confirm_factory_worker_production(uuid, text, text, integer, jsonb, uuid, uuid) to authenticated;
revoke all on function public.is_valid_factory_production_colors(jsonb) from public, anon, authenticated;
grant execute on function public.is_valid_factory_production_colors(jsonb) to authenticated;
revoke all on function public.factory_production_colors_match_quantity(jsonb, integer) from public, anon, authenticated;
grant execute on function public.factory_production_colors_match_quantity(jsonb, integer) to authenticated;
revoke all on function public.factory_order_original_delivery_cells(uuid) from public, anon, authenticated;
revoke all on function public.factory_order_worker_delivery_is_valid(uuid, integer, jsonb) from public, anon, authenticated;
revoke all on function public.read_factory_worker_delivery_models() from public, anon, authenticated;
grant execute on function public.read_factory_worker_delivery_models() to authenticated;
revoke all on function public.enable_factory_order_partial_delivery(uuid) from public, anon, authenticated;
grant execute on function public.enable_factory_order_partial_delivery(uuid) to authenticated;
revoke all on function public.submit_factory_worker_order_delivery(uuid, integer, jsonb) from public, anon, authenticated;
grant execute on function public.submit_factory_worker_order_delivery(uuid, integer, jsonb) to authenticated;
revoke all on function public.confirm_factory_worker_order_delivery(uuid) from public, anon, authenticated;
grant execute on function public.confirm_factory_worker_order_delivery(uuid) to authenticated;
revoke all on function public.reject_factory_worker_order_delivery(uuid) from public, anon, authenticated;
grant execute on function public.reject_factory_worker_order_delivery(uuid) to authenticated;

grant execute on function public.has_active_factory_role(text[]) to authenticated;
revoke all on function public.owns_factory_client_profile(uuid) from public, anon, authenticated;
grant execute on function public.owns_factory_client_profile(uuid) to authenticated;
revoke all on function public.create_factory_order_stages() from public, anon, authenticated;
revoke all on function public.sync_factory_client_profile() from public, anon, authenticated;
revoke all on function public.read_factory_orders_admin() from public, anon, authenticated;
grant execute on function public.read_factory_orders_admin() to authenticated;
revoke all on function public.read_factory_order_expenses_admin() from public, anon, authenticated;
grant execute on function public.read_factory_order_expenses_admin() to authenticated;
revoke all on function public.read_factory_client_order_expenses() from public, anon, authenticated;
grant execute on function public.read_factory_client_order_expenses() to authenticated;
revoke all on function public.admin_add_factory_order_expense(uuid, text, numeric, text) from public, anon, authenticated;
grant execute on function public.admin_add_factory_order_expense(uuid, text, numeric, text) to authenticated;
revoke all on function public.read_factory_orders_client() from public, anon, authenticated;
grant execute on function public.read_factory_orders_client() to authenticated;
revoke all on function public.read_factory_client_cash_transactions() from public, anon, authenticated;
grant execute on function public.read_factory_client_cash_transactions() to authenticated;
revoke all on function public.read_factory_client_fabric_stock() from public, anon, authenticated;
grant execute on function public.read_factory_client_fabric_stock() to authenticated;
revoke all on function public.submit_factory_client_model_request(text, text, integer, text, text) from public, anon, authenticated;
grant execute on function public.submit_factory_client_model_request(text, text, integer, text, text) to authenticated;
revoke all on function public.read_factory_cutting_clients() from public, anon, authenticated;
grant execute on function public.read_factory_cutting_clients() to authenticated;
revoke all on function public.save_factory_order(uuid, uuid, text, text, integer, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb, text[], text, jsonb, numeric, text, text) from public, anon, authenticated;
grant execute on function public.save_factory_order(uuid, uuid, text, text, integer, integer, text, text, text, text, text, integer, numeric, numeric, date, text, text, jsonb, text, jsonb, text[], text, jsonb, numeric, text, text) to authenticated;
revoke all on function public.admin_record_factory_brand_cash_entry(text, text, text, numeric, uuid) from public, anon, authenticated;
grant execute on function public.admin_record_factory_brand_cash_entry(text, text, text, numeric, uuid) to authenticated;
revoke all on function public.admin_receive_factory_brand_inventory(uuid, text, text, text, numeric, numeric, text) from public, anon, authenticated;
grant execute on function public.admin_receive_factory_brand_inventory(uuid, text, text, text, numeric, numeric, text) to authenticated;
revoke all on function public.admin_record_factory_brand_model(text, integer, numeric, numeric, jsonb, uuid, numeric, numeric, numeric) from public, anon, authenticated;
revoke all on function public.admin_quick_create_factory_brand_model(text, jsonb) from public, anon, authenticated;
grant execute on function public.admin_quick_create_factory_brand_model(text, jsonb) to authenticated;
revoke all on function public.admin_add_factory_brand_model_component(uuid, text) from public, anon, authenticated;
grant execute on function public.admin_add_factory_brand_model_component(uuid, text) to authenticated;
revoke all on function public.admin_update_factory_brand_model_pricing(uuid, numeric, numeric) from public, anon, authenticated;
grant execute on function public.admin_update_factory_brand_model_pricing(uuid, numeric, numeric) to authenticated;
revoke all on function public.admin_consume_factory_brand_model_material(uuid, uuid, text, numeric, numeric, text) from public, anon, authenticated;
grant execute on function public.admin_consume_factory_brand_model_material(uuid, uuid, text, numeric, numeric, text) to authenticated;
revoke all on function public.admin_create_factory_brand_sewing_transfer(numeric, text) from public, anon, authenticated;
grant execute on function public.admin_create_factory_brand_sewing_transfer(numeric, text) to authenticated;
revoke all on function public.admin_confirm_factory_brand_sewing_transfer(uuid) from public, anon, authenticated;
grant execute on function public.admin_confirm_factory_brand_sewing_transfer(uuid) to authenticated;
revoke all on function public.admin_record_factory_brand_cutting(uuid, uuid, integer, jsonb, numeric, text, text, uuid, integer) from public, anon, authenticated;
grant execute on function public.admin_record_factory_brand_cutting(uuid, uuid, integer, jsonb, numeric, text, text, uuid, integer) to authenticated;
revoke all on function public.admin_update_factory_brand_model_status(uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.admin_update_factory_brand_model_status(uuid, text, text, text) to authenticated;
revoke all on function public.admin_record_factory_brand_work_assignment(uuid, text, text, integer, numeric, text) from public, anon, authenticated;
grant execute on function public.admin_record_factory_brand_work_assignment(uuid, text, text, integer, numeric, text) to authenticated;
revoke all on function public.admin_update_factory_brand_work_assignment_status(uuid, text) from public, anon, authenticated;
grant execute on function public.admin_update_factory_brand_work_assignment_status(uuid, text) to authenticated;
revoke all on function public.admin_pay_factory_brand_work_assignment(uuid, numeric, text) from public, anon, authenticated;
grant execute on function public.admin_pay_factory_brand_work_assignment(uuid, numeric, text) to authenticated;
revoke all on function public.admin_create_factory_brand_fabric_supplier(text) from public, anon, authenticated;
grant execute on function public.admin_create_factory_brand_fabric_supplier(text) to authenticated;
revoke all on function public.admin_record_factory_brand_fabric_invoice(text, text, jsonb, numeric, text, date, date, integer, text) from public, anon, authenticated;
grant execute on function public.admin_record_factory_brand_fabric_invoice(text, text, jsonb, numeric, text, date, date, integer, text) to authenticated;
revoke all on function public.admin_pay_factory_brand_fabric_supplier(uuid, numeric, text, text, date) from public, anon, authenticated;
grant execute on function public.admin_pay_factory_brand_fabric_supplier(uuid, numeric, text, text, date) to authenticated;
revoke all on function public.admin_update_factory_order_stage_status(uuid, text) from public, anon, authenticated;
grant execute on function public.admin_update_factory_order_stage_status(uuid, text) to authenticated;
revoke all on function public.admin_update_factory_order_metadata(uuid, text, text, text, numeric, numeric, jsonb, jsonb) from public, anon, authenticated;
grant execute on function public.admin_update_factory_order_metadata(uuid, text, text, text, numeric, numeric, jsonb, jsonb) to authenticated;
revoke all on function public.admin_set_factory_order_status(uuid, text) from public, anon, authenticated;
grant execute on function public.admin_set_factory_order_status(uuid, text) to authenticated;
revoke all on function public.record_factory_delivery(uuid, integer, text) from public, anon, authenticated;
grant execute on function public.record_factory_delivery(uuid, integer, text) to authenticated;
revoke all on function public.record_factory_delivery_with_distribution(uuid, integer, text, jsonb) from public, anon, authenticated;
grant execute on function public.record_factory_delivery_with_distribution(uuid, integer, text, jsonb) to authenticated;
revoke all on function public.record_factory_component_delivery(uuid, text, integer, integer, text) from public, anon, authenticated;
grant execute on function public.record_factory_component_delivery(uuid, text, integer, integer, text) to authenticated;
revoke all on function public.complete_factory_handover(uuid, integer, text) from public, anon, authenticated;
grant execute on function public.complete_factory_handover(uuid, integer, text) to authenticated;
revoke all on function public.admin_update_factory_delivery_quantity(uuid, uuid, integer) from public, anon, authenticated;
grant execute on function public.admin_update_factory_delivery_quantity(uuid, uuid, integer) to authenticated;
revoke all on function public.calculate_factory_cutting_breakdown(jsonb, jsonb) from public, anon, authenticated;
revoke all on function public.admin_create_factory_cutting_request(uuid, uuid, jsonb, text) from public, anon, authenticated;
grant execute on function public.admin_create_factory_cutting_request(uuid, uuid, jsonb, text) to authenticated;
revoke all on function public.replace_factory_cutting_request_reservations(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.admin_create_factory_model_cutting_request(uuid, uuid, jsonb, text) from public, anon, authenticated;
grant execute on function public.admin_create_factory_model_cutting_request(uuid, uuid, jsonb, text) to authenticated;
revoke all on function public.admin_update_factory_cutting_request(uuid, uuid, jsonb, text, text) from public, anon, authenticated;
grant execute on function public.admin_update_factory_cutting_request(uuid, uuid, jsonb, text, text) to authenticated;
revoke all on function public.admin_update_factory_model_image(uuid, text) from public, anon, authenticated;
grant execute on function public.admin_update_factory_model_image(uuid, text) to authenticated;
revoke all on function public.admin_create_factory_model(uuid, uuid, text, text, text) from public, anon, authenticated;
grant execute on function public.admin_create_factory_model(uuid, uuid, text, text, text) to authenticated;
revoke all on function public.next_factory_model_serial(uuid) from public, anon, authenticated;
revoke all on function public.admin_delete_factory_model_catalog(uuid) from public, anon, authenticated;
grant execute on function public.admin_delete_factory_model_catalog(uuid) to authenticated;
revoke all on function public.admin_delete_factory_cutting_request(uuid) from public, anon, authenticated;
grant execute on function public.admin_delete_factory_cutting_request(uuid) to authenticated;
revoke all on function public.admin_archive_factory_order(uuid) from public, anon, authenticated;
grant execute on function public.admin_archive_factory_order(uuid) to authenticated;
revoke all on function public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text, uuid, uuid, uuid, jsonb, text, boolean) from public, anon, authenticated;
grant execute on function public.submit_factory_cutting(uuid, uuid, text, text, jsonb, jsonb, text, text, text, integer, text, uuid, numeric, text, uuid, uuid, uuid, jsonb, text, boolean) to authenticated;
revoke all on function public.submit_factory_set_component_cutting(uuid, text, jsonb, jsonb, jsonb, text, text, text) from public, anon, authenticated;
grant execute on function public.submit_factory_set_component_cutting(uuid, text, jsonb, jsonb, jsonb, text, text, text) to authenticated;
revoke all on function public.submit_factory_pending_set_component_cutting(uuid, text, jsonb, jsonb, jsonb, text, text, text) from public, anon, authenticated;
grant execute on function public.submit_factory_pending_set_component_cutting(uuid, text, jsonb, jsonb, jsonb, text, text, text) to authenticated;
revoke all on function public.admin_approve_factory_cutting_story(uuid, text) from public, anon, authenticated;
grant execute on function public.admin_approve_factory_cutting_story(uuid, text) to authenticated;
revoke all on function public.admin_reject_factory_cutting_story(uuid) from public, anon, authenticated;
grant execute on function public.admin_reject_factory_cutting_story(uuid) to authenticated;
revoke all on function public.update_factory_cutting_progress(uuid, jsonb, jsonb, text, integer, text, uuid, numeric, text, jsonb) from public, anon, authenticated;
grant execute on function public.update_factory_cutting_progress(uuid, jsonb, jsonb, text, integer, text, uuid, numeric, text, jsonb) to authenticated;
revoke all on function public.admin_update_factory_cutting_details(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.admin_update_factory_cutting_details(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text, text, jsonb) to authenticated;
revoke all on function public.update_factory_sewing_details(uuid, integer, text) from public, anon, authenticated;
grant execute on function public.update_factory_sewing_details(uuid, integer, text) to authenticated;
revoke all on function public.save_factory_fabric(uuid, text, text, text, text, text) from public, anon, authenticated;
grant execute on function public.save_factory_fabric(uuid, text, text, text, text, text) to authenticated;
revoke all on function public.record_factory_fabric_receipt(uuid, numeric, timestamptz, text) from public, anon, authenticated;
grant execute on function public.record_factory_fabric_receipt(uuid, numeric, timestamptz, text) to authenticated;
revoke all on function public.record_factory_fabric_receipts(jsonb, timestamptz, text) from public, anon, authenticated;
grant execute on function public.record_factory_fabric_receipts(jsonb, timestamptz, text) to authenticated;
revoke all on function public.register_factory_incoming_fabric(uuid, text, text, text, numeric, text, timestamptz, text) from public, anon, authenticated;
grant execute on function public.register_factory_incoming_fabric(uuid, text, text, text, numeric, text, timestamptz, text) to authenticated;
revoke all on function public.register_factory_incoming_fabrics(uuid, jsonb, timestamptz, text) from public, anon, authenticated;
grant execute on function public.register_factory_incoming_fabrics(uuid, jsonb, timestamptz, text) to authenticated;
revoke all on function public.assign_factory_incoming_fabric(uuid, uuid) from public, anon, authenticated;
grant execute on function public.assign_factory_incoming_fabric(uuid, uuid) to authenticated;
revoke all on function public.update_factory_fabric_inventory(uuid, text, text, text, text, text, uuid, numeric) from public, anon, authenticated;
grant execute on function public.update_factory_fabric_inventory(uuid, text, text, text, text, text, uuid, numeric) to authenticated;
revoke all on function public.adjust_factory_fabric_stock(uuid, numeric, timestamptz, text) from public, anon, authenticated;
grant execute on function public.adjust_factory_fabric_stock(uuid, numeric, timestamptz, text) to authenticated;
revoke all on function public.record_factory_fabric_withdrawal(uuid, numeric, timestamptz, text) from public, anon, authenticated;
grant execute on function public.record_factory_fabric_withdrawal(uuid, numeric, timestamptz, text) to authenticated;
revoke all on function public.delete_factory_fabric(uuid) from public, anon, authenticated;
grant execute on function public.delete_factory_fabric(uuid) to authenticated;
revoke all on function public.reconcile_factory_fabric_usage(uuid, uuid, numeric, text) from public, anon, authenticated;
revoke all on function public.guard_factory_financial_history() from public, anon, authenticated;
revoke all on function public.emit_factory_live_signal() from public, anon, authenticated;
revoke all on function public.emit_factory_client_live_signal() from public, anon, authenticated;
revoke all on function public.record_factory_auth_event(text) from public, anon, authenticated;
grant execute on function public.record_factory_auth_event(text) to authenticated;
revoke all on function public.mark_factory_cutting_ready(uuid) from public, anon, authenticated;
grant execute on function public.mark_factory_cutting_ready(uuid) to authenticated;
revoke all on function public.finish_factory_cutting(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text, text, jsonb) from public, anon, authenticated;
grant execute on function public.finish_factory_cutting(uuid, jsonb, jsonb, text, text, integer, text, uuid, numeric, text, text, jsonb) to authenticated;
revoke all on function public.delete_factory_order(uuid) from public, anon, authenticated;
grant execute on function public.delete_factory_order(uuid) to authenticated;
revoke all on function public.delete_factory_client(uuid) from public, anon, authenticated;
grant execute on function public.delete_factory_client(uuid) to authenticated;
revoke all on function public.save_factory_payment(uuid, uuid, numeric, date, text, text, text) from public, anon, authenticated;
grant execute on function public.save_factory_payment(uuid, uuid, numeric, date, text, text, text) to authenticated;
revoke all on function public.save_factory_client_account_adjustment(uuid, numeric, text, text) from public, anon, authenticated;
grant execute on function public.save_factory_client_account_adjustment(uuid, numeric, text, text) to authenticated;
revoke all on function public.settle_factory_client_account(uuid) from public, anon, authenticated;
grant execute on function public.settle_factory_client_account(uuid) to authenticated;
revoke all on function public.ensure_factory_workforce_profile(uuid) from public, anon, authenticated;
grant execute on function public.ensure_factory_workforce_profile(uuid) to authenticated;
revoke all on function public.sync_factory_workforce_profile_trigger() from public, anon, authenticated;
revoke all on function public.save_factory_cash_transaction(text, text, text, numeric, text, timestamptz, uuid) from public, anon, authenticated;
grant execute on function public.save_factory_cash_transaction(text, text, text, numeric, text, timestamptz, uuid) to authenticated;
revoke all on function public.save_factory_account_expense(uuid, text, text, numeric, boolean, boolean, text, timestamptz) from public, anon, authenticated;
grant execute on function public.save_factory_account_expense(uuid, text, text, numeric, boolean, boolean, text, timestamptz) to authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('factory-model-images', 'factory-model-images', true, 26214400, null)
on conflict (id) do update
set public = excluded.public,
    file_size_limit = excluded.file_size_limit,
    allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "Factory staff upload model images" on storage.objects;
create policy "Factory staff upload model images"
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'factory-model-images'
    and (
      public.has_active_factory_role(array['admin', 'cutting'])
      or (
        name like ('worker-submissions/' || auth.uid()::text || '/%')
        and exists (
          select 1 from public.users
          where id = auth.uid()
            and role in ('worker', 'cutting', 'sewing')
            and status = 'active'
            and can_submit_production
        )
      )
      or (
        name like ('client-submissions/' || auth.uid()::text || '/%')
        and public.has_active_factory_role(array['client'])
        and exists (
          select 1 from public.factory_clients
          where user_id = auth.uid()
        )
      )
    )
  );

drop policy if exists "Factory admins delete model images" on storage.objects;
drop policy if exists "Factory staff delete eligible model images" on storage.objects;
create policy "Factory staff delete eligible model images"
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'factory-model-images'
    and (
      public.has_active_factory_role(array['admin'])
      or (
        public.has_active_factory_role(array['worker', 'cutting', 'sewing'])
        and name like ('worker-submissions/' || auth.uid()::text || '/%')
        and exists (
          select 1 from public.users
          where id = auth.uid()
            and role in ('worker', 'cutting', 'sewing')
            and status = 'active'
            and can_submit_production
        )
        and not exists (
          select 1 from public.factory_worker_production_submissions
          where worker_id = auth.uid()
            and image_path = name
        )
      )
      or (
        public.has_active_factory_role(array['client'])
        and name like ('client-submissions/' || auth.uid()::text || '/%')
        and exists (
          select 1 from public.factory_clients
          where user_id = auth.uid()
        )
        and not exists (
          select 1 from public.factory_client_model_requests
          where user_id = auth.uid()
            and image_path = name
        )
      )
    )
  );

-- Create this Auth user with email auto-confirmed before running the schema:
--   email: mohamed01007033454@gmail.com
-- Set its password privately in the Supabase Dashboard; never store it here.
update public.users as account
set name = 'ZERO0',
    username = 'ZERO0',
    email = auth_user.email,
    role = 'admin',
    status = 'active',
    updated_at = now()
from auth.users as auth_user
where account.id = auth_user.id
  and lower(auth_user.email) in (
    'mohamed01007033454@gmail.com',
    'zero0@accounts.al-motamayez.invalid'
  );

insert into public.users (id, name, username, email, role, status)
select auth_user.id, 'ZERO0', 'ZERO0', lower(auth_user.email), 'admin', 'active'
from auth.users as auth_user
where lower(auth_user.email) = 'mohamed01007033454@gmail.com'
on conflict (id) do update
set name = excluded.name,
    username = excluded.username,
    email = excluded.email,
    role = excluded.role,
    status = excluded.status,
    updated_at = now();

create table if not exists public.factory_notifications (
  id uuid primary key default gen_random_uuid(),
  recipient_user_id uuid references auth.users (id) on delete cascade,
  actor_user_id uuid references auth.users (id) on delete set null,
  event_type text not null,
  message text not null,
  target_hash text not null default '#dashboard',
  target_order_id uuid references public.orders (id) on delete set null,
  source_table text not null,
  source_id text not null,
  created_at timestamptz not null default now(),
  read_at timestamptz
);

create index if not exists factory_notifications_recipient_date_idx
  on public.factory_notifications (recipient_user_id, created_at desc);
create index if not exists factory_notifications_date_idx
  on public.factory_notifications (created_at desc);
create index if not exists factory_notifications_source_idx
  on public.factory_notifications (source_table, source_id, event_type);

alter table public.factory_notifications enable row level security;
revoke all on public.factory_notifications from public, anon, authenticated;
drop policy if exists "Factory accounts read relevant notifications" on public.factory_notifications;
create policy "Factory accounts read relevant notifications"
  on public.factory_notifications for select to authenticated
  using (
    public.is_active_factory_admin()
    or recipient_user_id = auth.uid()
  );
drop policy if exists "Factory accounts update relevant notification read state" on public.factory_notifications;
create policy "Factory accounts update relevant notification read state"
  on public.factory_notifications for update to authenticated
  using (
    public.is_active_factory_admin()
    or recipient_user_id = auth.uid()
  )
  with check (
    public.is_active_factory_admin()
    or recipient_user_id = auth.uid()
  );
grant select on public.factory_notifications to authenticated;
grant update (read_at) on public.factory_notifications to authenticated;

create or replace function public.emit_factory_notification()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  row_data jsonb;
  old_data jsonb;
  record_payload jsonb;
  recipient_id uuid;
  actor_id uuid := auth.uid();
  order_id_value uuid;
  customer_id_value uuid;
  order_name text;
  order_code text;
  quantity_value text;
  message_value text;
  event_value text;
  target_value text := '#dashboard';
begin
  if actor_id is null then
    if tg_op = 'DELETE' then
      return old;
    end if;
    return new;
  end if;

  if tg_op = 'DELETE' then
    row_data := to_jsonb(old);
  else
    row_data := to_jsonb(new);
  end if;
  if tg_op = 'UPDATE' then
    old_data := to_jsonb(old);
  end if;

  case tg_table_name
    when 'orders' then
      order_id_value := nullif(row_data->>'id', '')::uuid;
      if tg_op = 'DELETE' then
        recipient_id := nullif(row_data->>'client_id', '')::uuid;
        if recipient_id is null then
          select user_id into recipient_id
          from public.factory_clients
          where id = nullif(row_data->>'customer_id', '')::uuid;
        end if;
        order_name := coalesce(nullif(trim(row_data->>'model_name'), ''), nullif(trim(row_data->>'model_number'), ''), 'موديل بدون اسم');
        order_code := coalesce(nullif(trim(row_data->>'factory_model_code'), ''), nullif(trim(row_data->>'client_model_code'), ''), 'دون كود');
        quantity_value := coalesce(nullif(row_data->>'total_pieces', '0'), row_data->>'original_total_pieces', '0');
        target_value := '#orders';
        event_value := 'model_deleted';
        message_value := format('تم حذف الموديل %s - كود %s - العدد %s',
          order_name, order_code, quantity_value);
        order_id_value := null;
      else
      if tg_op = 'UPDATE'
        and row_data->>'status' is not distinct from old_data->>'status'
        and row_data->>'total_pieces' is not distinct from old_data->>'total_pieces'
        and row_data->>'model_name' is not distinct from old_data->>'model_name'
        and row_data->>'model_number' is not distinct from old_data->>'model_number'
        and row_data->>'factory_model_code' is not distinct from old_data->>'factory_model_code'
        and row_data->>'client_model_code' is not distinct from old_data->>'client_model_code' then
        return new;
      end if;
      select coalesce(factory_order.client_id, customer.user_id),
             coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'موديل بدون اسم'),
             coalesce(nullif(trim(factory_order.factory_model_code), ''), nullif(trim(factory_order.client_model_code), ''), 'دون كود'),
             coalesce(nullif(factory_order.total_pieces, 0), factory_order.original_total_pieces, 0)::text
        into recipient_id, order_name, order_code, quantity_value
      from public.orders as factory_order
      left join public.factory_clients as customer on customer.id = factory_order.customer_id
      where factory_order.id = order_id_value;
      target_value := '#orders';
      if tg_op = 'INSERT' then
        event_value := 'model_added';
        message_value := format('تم إضافة موديل %s - كود %s - العدد %s', order_name, order_code, coalesce(quantity_value, '0'));
      else
        event_value := 'model_updated';
        message_value := format('تم تحديث الموديل %s - كود %s - الحالة %s - العدد %s',
          order_name, order_code, coalesce(nullif(row_data->>'status', ''), 'غير محددة'), coalesce(quantity_value, '0'));
      end if;
      end if;

    when 'factory_order_expenses' then
      order_id_value := nullif(row_data->>'order_id', '')::uuid;
      select coalesce(factory_order.client_id, customer.user_id),
             coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'موديل بدون اسم'),
             coalesce(nullif(trim(factory_order.factory_model_code), ''), nullif(trim(factory_order.client_model_code), ''), 'دون كود')
        into recipient_id, order_name, order_code
      from public.orders as factory_order
      left join public.factory_clients as customer on customer.id = factory_order.customer_id
      where factory_order.id = order_id_value;
      target_value := '#orders';
      event_value := 'model_expense';
      message_value := format('تم إضافة مصروف للموديل %s - كود %s - السبب: %s - القيمة: %s ج.م',
        coalesce(order_name, 'موديل'), coalesce(order_code, 'دون كود'),
        coalesce(nullif(trim(row_data->>'description'), ''), 'مصروف تشغيل'),
        coalesce(row_data->>'amount', '0'));
      if row_data->>'expense_type' is distinct from 'customer_cash' then
        recipient_id := null;
      end if;

    when 'factory_cash_transactions' then
      if tg_op <> 'INSERT' or row_data->>'order_expense_id' is not null then
        return new;
      end if;
      if row_data->>'direction' = 'expense'
        and exists (
          select 1
          from public.factory_account_expenses as account_expense
          where account_expense.customer_id = nullif(row_data->>'customer_id', '')::uuid
            and account_expense.amount = (row_data->>'amount')::numeric
            and account_expense.description = row_data->>'description'
            and account_expense.occurred_at = (row_data->>'occurred_at')::timestamptz
            and account_expense.charge_to_customer
            and account_expense.cash_withdrawn
        ) then
        return new;
      end if;
      customer_id_value := nullif(row_data->>'customer_id', '')::uuid;
      select user_id into recipient_id
      from public.factory_clients
      where id = customer_id_value;
      order_id_value := nullif(row_data->>'order_id', '')::uuid;
      target_value := case when order_id_value is null then '#finance' else '#orders' end;
      if row_data->>'direction' = 'income' then
        event_value := 'payment_added';
        message_value := format('تم إضافة دفعة مالية بقيمة %s ج.م%s',
          coalesce(row_data->>'amount', '0'),
          case when nullif(trim(row_data->>'description'), '') is null then '' else format(' - %s', trim(row_data->>'description')) end);
      else
        event_value := 'cash_expense_added';
        message_value := format('تم تسجيل مصروف مالي بقيمة %s ج.م - %s',
          coalesce(row_data->>'amount', '0'), coalesce(nullif(trim(row_data->>'category'), ''), 'مصروف'));
      end if;

    when 'factory_account_expenses' then
      if tg_op <> 'INSERT' then
        return new;
      end if;
      customer_id_value := nullif(row_data->>'customer_id', '')::uuid;
      select user_id into recipient_id
      from public.factory_clients
      where id = customer_id_value;
      target_value := '#finance';
      event_value := 'account_expense_added';
      message_value := format('تم إضافة مصروف على الحساب بقيمة %s ج.م - %s: %s',
        coalesce(row_data->>'amount', '0'),
        coalesce(nullif(trim(row_data->>'category'), ''), 'مصروف'),
        coalesce(nullif(trim(row_data->>'description'), ''), 'دون تفاصيل'));
      if coalesce((row_data->>'charge_to_customer')::boolean, false) is false then
        recipient_id := null;
      end if;

    when 'factory_deliveries' then
      if tg_op <> 'INSERT' then
        return new;
      end if;
      order_id_value := nullif(row_data->>'order_id', '')::uuid;
      customer_id_value := nullif(row_data->>'customer_id', '')::uuid;
      select coalesce(factory_order.client_id, customer.user_id),
             coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'موديل بدون اسم'),
             coalesce(nullif(trim(factory_order.factory_model_code), ''), nullif(trim(factory_order.client_model_code), ''), 'دون كود')
        into recipient_id, order_name, order_code
      from public.orders as factory_order
      left join public.factory_clients as customer on customer.id = coalesce(factory_order.customer_id, customer_id_value)
      where factory_order.id = order_id_value;
      target_value := '#orders';
      event_value := 'delivery_added';
      message_value := format('تم تسجيل تسليم %s قطعة للموديل %s - كود %s',
        coalesce(row_data->>'quantity', '0'), coalesce(order_name, 'موديل'), coalesce(order_code, 'دون كود'));

    when 'production_stages' then
      order_id_value := nullif(row_data->>'order_id', '')::uuid;
      if tg_op = 'UPDATE'
        and row_data->>'status' is not distinct from old_data->>'status'
        and row_data->>'completed_quantity' is not distinct from old_data->>'completed_quantity' then
        return new;
      end if;
      select coalesce(factory_order.client_id, customer.user_id),
             coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'موديل بدون اسم'),
             coalesce(nullif(trim(factory_order.factory_model_code), ''), nullif(trim(factory_order.client_model_code), ''), 'دون كود')
        into recipient_id, order_name, order_code
      from public.orders as factory_order
      left join public.factory_clients as customer on customer.id = factory_order.customer_id
      where factory_order.id = order_id_value;
      target_value := '#orders';
      event_value := 'production_updated';
      message_value := format('تحديث مرحلة %s للموديل %s - كود %s: %s قطعة مكتملة، الحالة %s',
        coalesce(nullif(trim(row_data->>'stage_name'), ''), 'الإنتاج'),
        coalesce(order_name, 'موديل'), coalesce(order_code, 'دون كود'),
        coalesce(row_data->>'completed_quantity', '0'),
        coalesce(nullif(trim(row_data->>'status'), ''), 'قيد التنفيذ'));
      if nullif(row_data->>'worker_id', '') is not null
        and nullif(row_data->>'worker_id', '')::uuid is distinct from recipient_id then
        insert into public.factory_notifications (
          recipient_user_id, actor_user_id, event_type, message, target_hash,
          source_table, source_id
        )
        values (
          nullif(row_data->>'worker_id', '')::uuid, actor_id, 'assigned_work_updated',
          left(message_value, 1000), '#personal-account', tg_table_name,
          coalesce(row_data->>'id', '')
        );
      end if;

    when 'factory_records' then
      if tg_op = 'UPDATE' and row_data->'payload' is not distinct from old_data->'payload' then
        return new;
      end if;
      record_payload := coalesce(row_data->'payload', '{}'::jsonb);
      recipient_id := nullif(row_data->>'owner_id', '')::uuid;
      case row_data->>'collection'
        when 'payments' then
          event_value := case
            when tg_op = 'DELETE' then 'payment_deleted'
            when tg_op = 'UPDATE' then 'payment_updated'
            else 'payment_added'
          end;
          target_value := '#finance';
          if coalesce(record_payload->>'accountVoided', 'false') = 'true' then
            message_value := format('تم استبعاد دفعة مالية بقيمة %s ج.م من حساب العميل',
              coalesce(record_payload->>'amount', record_payload->>'value', '0'));
          else
            message_value := format('%s دفعة مالية بقيمة %s ج.م%s',
              case tg_op when 'DELETE' then 'تم حذف' when 'UPDATE' then 'تم تعديل' else 'تم إضافة' end,
              coalesce(record_payload->>'amount', record_payload->>'value', '0'),
              case when nullif(trim(coalesce(record_payload->>'reference', record_payload->>'notes', '')), '') is null
                then '' else format(' - %s', trim(coalesce(record_payload->>'reference', record_payload->>'notes'))) end);
          end if;
        when 'settlements' then
          event_value := 'account_settlement';
          target_value := '#finance';
          message_value := format('تم تسجيل تصفية حساب بقيمة %s ج.م',
            coalesce(record_payload->>'balance', record_payload->>'amount', '0'));
        when 'account_adjustments' then
          event_value := 'account_adjustment';
          target_value := '#finance';
          message_value := format('تم تسجيل تسوية على الحساب بقيمة %s ج.م - %s',
            coalesce(record_payload->>'amount', '0'),
            coalesce(nullif(trim(record_payload->>'reason'), ''), 'تسوية حساب'));
        when 'tasks' then
          event_value := 'work_task';
          target_value := '#dashboard';
          message_value := format('تم تحديث مهمة عمل: %s',
            coalesce(nullif(trim(record_payload->>'task'), ''), nullif(trim(record_payload->>'title'), ''), 'مهمة جديدة'));
        when 'advances' then
          event_value := 'workforce_advance';
          target_value := '#personal-account';
          message_value := format('تم تسجيل سلفة بقيمة %s ج.م', coalesce(record_payload->>'amount', '0'));
        when 'payroll' then
          event_value := 'workforce_payroll';
          target_value := '#personal-account';
          message_value := format('تم تسجيل دفعة أجر بقيمة %s ج.م', coalesce(record_payload->>'amount', '0'));
        else
          event_value := 'account_activity';
          target_value := '#personal-account';
          message_value := format('تم تحديث سجل %s', coalesce(row_data->>'collection', 'الحساب'));
      end case;

    when 'factory_client_model_requests' then
      if tg_op = 'UPDATE' and row_data->>'status' is not distinct from old_data->>'status' then
        return new;
      end if;
      recipient_id := nullif(row_data->>'user_id', '')::uuid;
      target_value := '#model-requests';
      event_value := 'model_request_updated';
      message_value := format('تم تحديث طلب الموديل %s - الحالة: %s',
        coalesce(nullif(trim(row_data->>'model_name'), ''), 'بدون اسم'),
        coalesce(nullif(trim(row_data->>'status'), ''), 'قيد المراجعة'));

    when 'factory_worker_production_submissions' then
      if tg_op = 'UPDATE' and row_data->>'status' is not distinct from old_data->>'status' then
        return new;
      end if;
      recipient_id := nullif(row_data->>'worker_id', '')::uuid;
      target_value := '#dashboard';
      event_value := 'production_submission';
      message_value := format('تم تحديث تسليم إنتاج %s - العدد %s - الحالة %s',
        coalesce(nullif(trim(row_data->>'model_name'), ''), 'بدون اسم'),
        coalesce(row_data->>'quantity', '0'),
        coalesce(nullif(trim(row_data->>'status'), ''), 'بانتظار المراجعة'));

    when 'factory_finished_goods' then
      if tg_op <> 'INSERT' then
        return new;
      end if;
      customer_id_value := nullif(row_data->>'customer_id', '')::uuid;
      select user_id into recipient_id
      from public.factory_clients
      where id = customer_id_value;
      order_id_value := nullif(row_data->>'order_id', '')::uuid;
      target_value := case when order_id_value is null then '#dashboard' else '#orders' end;
      event_value := 'finished_goods_received';
      message_value := format('تم استلام إنتاج موديل %s - العدد %s',
        coalesce(nullif(trim(row_data->>'model_name'), ''), 'بدون اسم'),
        coalesce(row_data->>'quantity', '0'));

    when 'factory_fabric_transactions' then
      if tg_op <> 'INSERT' then
        return new;
      end if;
      target_value := '#records';
      event_value := 'fabric_movement';
      message_value := format('حركة مخزون قماش: %s %s - %s',
        coalesce(row_data->>'quantity', '0'),
        coalesce(nullif(trim(row_data->>'transaction_type'), ''), 'تحديث'),
        coalesce(nullif(trim(row_data->>'notes'), ''), 'دون تفاصيل'));

    when 'factory_auth_events' then
      if tg_op <> 'INSERT' then
        return new;
      end if;
      recipient_id := null;
      target_value := '#clients';
      event_value := 'account_access';
      select coalesce(nullif(trim(account.username), ''), nullif(trim(account.name), ''), row_data->>'user_id')
        into order_name
      from public.users as account
      where account.id = nullif(row_data->>'user_id', '')::uuid;
      message_value := format('نشاط حساب %s: %s',
        coalesce(order_name, 'غير معروف'),
        coalesce(nullif(trim(row_data->>'event_type'), ''), 'تسجيل دخول'));

    when 'factory_clients' then
      if tg_op = 'UPDATE'
        and row_data->>'name' is not distinct from old_data->>'name'
        and row_data->>'brand_name' is not distinct from old_data->>'brand_name' then
        return new;
      end if;
      recipient_id := null;
      target_value := '#clients';
      event_value := 'client_profile_updated';
      message_value := format('%s ملف العميل %s',
        case when tg_op = 'INSERT' then 'تم إنشاء' else 'تم تحديث' end,
        coalesce(nullif(trim(row_data->>'name'), ''), 'بدون اسم'));

    when 'users' then
      if tg_op = 'UPDATE'
        and row_data->>'name' is not distinct from old_data->>'name'
        and row_data->>'username' is not distinct from old_data->>'username'
        and row_data->>'role' is not distinct from old_data->>'role'
        and row_data->>'status' is not distinct from old_data->>'status' then
        return new;
      end if;
      recipient_id := null;
      target_value := '#clients';
      event_value := 'user_account_updated';
      message_value := format('%s حساب %s - الدور %s - الحالة %s',
        case tg_op when 'INSERT' then 'تم إنشاء' when 'DELETE' then 'تم حذف' else 'تم تحديث' end,
        coalesce(nullif(trim(row_data->>'name'), ''), nullif(trim(row_data->>'username'), ''), row_data->>'id'),
        coalesce(nullif(trim(row_data->>'role'), ''), 'غير محدد'),
        coalesce(nullif(trim(row_data->>'status'), ''), 'غير محددة'));

    when 'factory_fabrics' then
      if tg_op = 'UPDATE'
        and row_data->>'quantity_available' is not distinct from old_data->>'quantity_available'
        and row_data->>'name' is not distinct from old_data->>'name' then
        return new;
      end if;
      recipient_id := null;
      target_value := '#records';
      event_value := 'fabric_stock_updated';
      message_value := format('تم تحديث مخزون القماش %s - الرصيد %s %s',
        coalesce(nullif(trim(row_data->>'name'), ''), 'بدون اسم'),
        coalesce(row_data->>'quantity_available', '0'),
        coalesce(nullif(trim(row_data->>'unit'), ''), ''));

    when 'factory_worker_order_deliveries' then
      if tg_op = 'UPDATE' and row_data->>'status' is not distinct from old_data->>'status' then
        return new;
      end if;
      order_id_value := nullif(row_data->>'order_id', '')::uuid;
      select coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'موديل بدون اسم'),
             coalesce(nullif(trim(factory_order.factory_model_code), ''), nullif(trim(factory_order.client_model_code), ''), 'دون كود')
        into order_name, order_code
      from public.orders as factory_order
      where factory_order.id = order_id_value;
      recipient_id := nullif(row_data->>'worker_id', '')::uuid;
      target_value := '#dashboard';
      event_value := 'worker_delivery_submission';
      message_value := format('تم %s تسليم العامل للموديل %s - كود %s - العدد %s',
        case row_data->>'status'
          when 'confirmed' then 'اعتماد'
          when 'rejected' then 'رفض'
          else 'تسجيل'
        end,
        coalesce(order_name, 'موديل'), coalesce(order_code, 'دون كود'),
        coalesce(row_data->>'quantity', '0'));

    else
      if tg_op = 'DELETE' then
        return old;
      end if;
      return new;
  end case;

  insert into public.factory_notifications (
    recipient_user_id, actor_user_id, event_type, message, target_hash,
    target_order_id, source_table, source_id
  )
  values (
    recipient_id, actor_id, event_value, left(message_value, 1000), target_value,
    order_id_value, tg_table_name, coalesce(row_data->>'id', '')
  );

  if tg_op = 'DELETE' then
    return old;
  end if;
  return new;
end;
$$;

insert into public.factory_notifications (
  event_type, message, target_hash, target_order_id, source_table, source_id, created_at, read_at
)
select history.event_type, left(history.message, 1000), history.target_hash,
       history.target_order_id, history.source_table, history.source_id,
       history.created_at, history.created_at
from (
  select 'history_model'::text as event_type,
         format('سجل سابق: موديل %s - كود %s - العدد %s',
           coalesce(nullif(trim(model_name), ''), nullif(trim(model_number), ''), 'بدون اسم'),
           coalesce(nullif(trim(factory_model_code), ''), nullif(trim(client_model_code), ''), 'دون كود'),
           total_pieces::text) as message,
         '#orders'::text as target_hash, id as target_order_id,
         'orders'::text as source_table, id::text as source_id, created_at
  from public.orders
  union all
  select 'history_model_expense',
         format('سجل سابق: مصروف موديل %s - كود %s - السبب: %s - القيمة: %s ج.م',
           coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'بدون اسم'),
           coalesce(nullif(trim(factory_order.factory_model_code), ''), nullif(trim(factory_order.client_model_code), ''), 'دون كود'),
           description, amount::text),
         '#orders', order_id, 'factory_order_expenses', factory_order_expense.id::text, factory_order_expense.created_at
  from public.factory_order_expenses as factory_order_expense
  join public.orders as factory_order on factory_order.id = factory_order_expense.order_id
  union all
  select 'history_cash_transaction',
         format('سجل سابق: حركة خزينة %s بقيمة %s ج.م - %s',
           direction, amount::text, coalesce(nullif(trim(description), ''), nullif(trim(category), ''), 'دون تفاصيل')),
         case when order_id is null then '#finance' else '#orders' end,
         order_id, 'factory_cash_transactions', id::text, occurred_at
  from public.factory_cash_transactions
  where order_expense_id is null
    and not exists (
      select 1
      from public.factory_account_expenses as account_expense
      where account_expense.customer_id = factory_cash_transactions.customer_id
        and account_expense.amount = factory_cash_transactions.amount
        and account_expense.description = factory_cash_transactions.description
        and account_expense.occurred_at = factory_cash_transactions.occurred_at
        and account_expense.charge_to_customer
        and account_expense.cash_withdrawn
    )
  union all
  select 'history_account_expense',
         format('سجل سابق: مصروف حساب %s بقيمة %s ج.م - %s',
           coalesce(nullif(trim(category), ''), 'مصروف'), amount::text, description),
         '#finance', null::uuid, 'factory_account_expenses', id::text, occurred_at
  from public.factory_account_expenses
  union all
  select 'history_delivery',
         format('سجل سابق: تسليم %s قطعة للموديل %s',
           delivery.quantity::text,
           coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'بدون اسم')),
         '#orders', delivery.order_id, 'factory_deliveries', delivery.id::text, delivery.delivered_at
  from public.factory_deliveries as delivery
  join public.orders as factory_order on factory_order.id = delivery.order_id
  union all
  select 'history_production_stage',
         format('سجل سابق: مرحلة %s للموديل %s - الحالة %s - المنجز %s قطعة',
           stage.stage_name,
           coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'بدون اسم'),
           stage.status, stage.completed_quantity::text),
         '#orders', stage.order_id, 'production_stages', stage.id::text, stage.updated_at
  from public.production_stages as stage
  join public.orders as factory_order on factory_order.id = stage.order_id
  union all
  select 'history_factory_record',
         format('سجل سابق: %s - %s',
           coalesce(nullif(trim(factory_record.collection), ''), 'سجل مصنع'),
           coalesce(nullif(trim(factory_record.payload->>'description'), ''),
                    nullif(trim(factory_record.payload->>'task'), ''),
                    nullif(trim(factory_record.payload->>'amount'), ''),
                    'تم حفظ سجل')),
         case when factory_record.collection in ('payments', 'settlements', 'account_adjustments') then '#finance'
              when factory_record.collection = 'tasks' then '#dashboard'
              else '#personal-account' end,
         null::uuid, 'factory_records', factory_record.id::text, factory_record.created_at
  from public.factory_records as factory_record
  union all
  select 'history_model_request',
         format('سجل سابق: طلب موديل %s - الحالة %s',
           coalesce(nullif(trim(model_name), ''), 'بدون اسم'), status),
         '#model-requests', null::uuid, 'factory_client_model_requests', id::text, created_at
  from public.factory_client_model_requests
  union all
  select 'history_worker_submission',
         format('سجل سابق: تسليم إنتاج %s - العدد %s - الحالة %s',
           coalesce(nullif(trim(model_name), ''), 'بدون اسم'), quantity::text, status),
         '#dashboard', null::uuid, 'factory_worker_production_submissions', id::text, created_at
  from public.factory_worker_production_submissions
  union all
  select 'history_worker_order_delivery',
         format('سجل سابق: تسليم العامل للموديل %s - العدد %s - الحالة %s',
           coalesce(nullif(trim(factory_order.model_name), ''), nullif(trim(factory_order.model_number), ''), 'بدون اسم'),
           submission.quantity::text, submission.status),
         '#orders', submission.order_id, 'factory_worker_order_deliveries', submission.id::text, submission.created_at
  from public.factory_worker_order_deliveries as submission
  join public.orders as factory_order on factory_order.id = submission.order_id
  union all
  select 'history_finished_goods',
         format('سجل سابق: استلام إنتاج موديل %s - العدد %s',
           coalesce(nullif(trim(model_name), ''), 'بدون اسم'), quantity::text),
         case when order_id is null then '#dashboard' else '#orders' end,
         order_id, 'factory_finished_goods', id::text, confirmed_at
  from public.factory_finished_goods
  union all
  select 'history_fabric_transaction',
         format('سجل سابق: حركة قماش %s %s - %s',
           quantity::text, transaction_type, coalesce(nullif(trim(notes), ''), 'دون تفاصيل')),
         '#records', null::uuid, 'factory_fabric_transactions', id::text, created_at
  from public.factory_fabric_transactions
  union all
  select 'history_auth_event',
         format('سجل سابق: نشاط حساب %s - %s',
           coalesce(nullif(trim(account.username), ''), nullif(trim(account.name), ''), auth_event.user_id::text),
           auth_event.event_type),
         '#clients', null::uuid, 'factory_auth_events', auth_event.id::text, auth_event.occurred_at
  from public.factory_auth_events as auth_event
  left join public.users as account on account.id = auth_event.user_id
  union all
  select 'history_client_profile',
         format('سجل سابق: ملف العميل %s', coalesce(nullif(trim(name), ''), 'بدون اسم')),
         '#clients', null::uuid, 'factory_clients', id::text, created_at
  from public.factory_clients
  union all
  select 'history_user_account',
         format('سجل سابق: حساب %s - الدور %s - الحالة %s',
           coalesce(nullif(trim(name), ''), nullif(trim(username), ''), id::text),
           coalesce(nullif(trim(role), ''), 'غير محدد'),
           coalesce(nullif(trim(status), ''), 'غير محددة')),
         '#clients', null::uuid, 'users', id::text, created_at
  from public.users
  union all
  select 'history_fabric_stock',
         format('سجل سابق: رصيد القماش %s - الكمية %s %s',
           coalesce(nullif(trim(name), ''), 'بدون اسم'),
           quantity_available::text, coalesce(nullif(trim(unit), ''), '')),
         '#records', null::uuid, 'factory_fabrics', id::text, updated_at
  from public.factory_fabrics
) as history
where not exists (
  select 1
  from public.factory_notifications as existing_notification
  where existing_notification.source_table = history.source_table
    and existing_notification.source_id = history.source_id
    and existing_notification.event_type = history.event_type
);

drop trigger if exists factory_notifications_orders on public.orders;
create trigger factory_notifications_orders after insert or update or delete on public.orders
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_order_expenses on public.factory_order_expenses;
create trigger factory_notifications_order_expenses after insert on public.factory_order_expenses
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_cash_transactions on public.factory_cash_transactions;
create trigger factory_notifications_cash_transactions after insert on public.factory_cash_transactions
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_account_expenses on public.factory_account_expenses;
create trigger factory_notifications_account_expenses after insert on public.factory_account_expenses
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_deliveries on public.factory_deliveries;
create trigger factory_notifications_deliveries after insert on public.factory_deliveries
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_production_stages on public.production_stages;
create trigger factory_notifications_production_stages after insert or update on public.production_stages
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_records on public.factory_records;
create trigger factory_notifications_records after insert or update or delete on public.factory_records
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_client_model_requests on public.factory_client_model_requests;
create trigger factory_notifications_client_model_requests after insert or update on public.factory_client_model_requests
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_worker_submissions on public.factory_worker_production_submissions;
create trigger factory_notifications_worker_submissions after insert or update on public.factory_worker_production_submissions
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_worker_order_deliveries on public.factory_worker_order_deliveries;
create trigger factory_notifications_worker_order_deliveries after insert or update on public.factory_worker_order_deliveries
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_finished_goods on public.factory_finished_goods;
create trigger factory_notifications_finished_goods after insert on public.factory_finished_goods
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_fabric_transactions on public.factory_fabric_transactions;
create trigger factory_notifications_fabric_transactions after insert on public.factory_fabric_transactions
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_auth_events on public.factory_auth_events;
create trigger factory_notifications_auth_events after insert on public.factory_auth_events
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_clients on public.factory_clients;
create trigger factory_notifications_clients after insert or update on public.factory_clients
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_fabrics on public.factory_fabrics;
create trigger factory_notifications_fabrics after insert or update on public.factory_fabrics
  for each row execute function public.emit_factory_notification();
drop trigger if exists factory_notifications_users on public.users;
create trigger factory_notifications_users after insert or update or delete on public.users
  for each row execute function public.emit_factory_notification();

revoke all on function public.emit_factory_notification() from public, anon, authenticated;

do $$
declare
  table_name text;
  publication_covers_all boolean;
  publication_includes_public_schema boolean;
begin
  if not exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    execute 'create publication supabase_realtime';
  end if;

  select puballtables into publication_covers_all
  from pg_publication
  where pubname = 'supabase_realtime';
  select exists (
    select 1
    from pg_publication_namespace as publication_namespace
    join pg_publication as publication
      on publication.oid = publication_namespace.pnpubid
    where publication.pubname = 'supabase_realtime'
      and publication_namespace.pnnspid = 'public'::regnamespace
  ) into publication_includes_public_schema;

  if publication_covers_all or publication_includes_public_schema then
    raise warning 'supabase_realtime publishes all public tables; switch it to explicit tables if column-level financial privacy is required.';
  end if;

  if not publication_covers_all and not publication_includes_public_schema then
    foreach table_name in array array['orders', 'production_stages'] loop
      if exists (
        select 1 from pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'public'
          and tablename = table_name
      ) then
        execute format('alter publication supabase_realtime drop table public.%I', table_name);
      end if;
    end loop;
  end if;

  if not publication_covers_all and not publication_includes_public_schema then
    foreach table_name in array array[
      'factory_live_signals',
      'factory_auth_events',
      'factory_fabrics',
      'factory_fabric_transactions',
      'factory_cash_transactions',
      'factory_account_expenses',
      'users',
      'factory_clients',
      'factory_records',
      'factory_deliveries',
      'factory_worker_order_deliveries',
      'factory_worker_production_submissions',
      'factory_finished_goods',
      'factory_client_model_requests',
      'factory_cutting_stories',
      'factory_notifications',
      'factory_brand_models',
      'factory_brand_model_components',
      'factory_brand_inventory_items',
      'factory_brand_model_materials',
      'factory_brand_cash_transactions',
      'factory_brand_inventory_transactions',
      'factory_brand_sewing_transfers',
      'factory_brand_cutting_records',
      'factory_brand_work_assignments',
      'factory_brand_work_payments',
      'factory_brand_fabric_purchases',
      'factory_brand_fabric_purchase_items',
      'factory_brand_fabric_supplier_payments',
      'factory_brand_fabric_suppliers'
    ] loop
      if not exists (
        select 1
        from pg_publication_tables
        where pubname = 'supabase_realtime'
          and schemaname = 'public'
          and tablename = table_name
      ) then
        execute format('alter publication supabase_realtime add table public.%I', table_name);
      end if;
    end loop;
  end if;
end;
$$;

alter table public.orders replica identity full;
alter table public.production_stages replica identity full;
alter table public.factory_fabrics replica identity full;
alter table public.factory_fabric_transactions replica identity full;
alter table public.factory_auth_events replica identity full;
alter table public.users replica identity full;
alter table public.factory_cash_transactions replica identity full;
alter table public.factory_worker_order_deliveries replica identity full;
alter table public.factory_worker_production_submissions replica identity full;
alter table public.factory_finished_goods replica identity full;
alter table public.factory_brand_models replica identity full;
alter table public.factory_brand_model_components replica identity full;
alter table public.factory_brand_inventory_items replica identity full;
alter table public.factory_brand_model_materials replica identity full;
alter table public.factory_brand_cash_transactions replica identity full;
alter table public.factory_brand_inventory_transactions replica identity full;
alter table public.factory_brand_sewing_transfers replica identity full;
alter table public.factory_brand_cutting_records replica identity full;
alter table public.factory_brand_work_assignments replica identity full;
alter table public.factory_brand_work_payments replica identity full;
alter table public.factory_brand_fabric_purchases replica identity full;
alter table public.factory_brand_fabric_purchase_items replica identity full;
alter table public.factory_brand_fabric_supplier_payments replica identity full;
alter table public.factory_brand_fabric_suppliers replica identity full;
alter table public.factory_client_model_requests replica identity full;
alter table public.factory_cutting_stories replica identity full;
alter table public.factory_notifications replica identity full;

alter table public.factory_model_catalog
  add column if not exists merged_into_order_id uuid references public.orders (id) on delete set null,
  add column if not exists merged_into_catalog_model_id uuid references public.factory_model_catalog (id) on delete set null,
  add column if not exists merged_at timestamptz;

alter table public.factory_client_model_requests
  add column if not exists merged_into_order_id uuid references public.orders (id) on delete set null,
  add column if not exists merged_into_catalog_model_id uuid references public.factory_model_catalog (id) on delete set null,
  add column if not exists merged_at timestamptz;

alter table public.factory_client_model_requests
  drop constraint if exists factory_client_model_requests_status_check,
  add constraint factory_client_model_requests_status_check
    check (status in ('pending', 'reviewed', 'accepted', 'rejected', 'merged'));

drop function if exists public.admin_merge_factory_client_model(text, uuid, text, uuid);
create or replace function public.admin_merge_factory_client_model(
  requested_source_type text,
  requested_source_id uuid,
  requested_target_type text,
  requested_target_id uuid,
  requested_source_model_image_url text
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  source_order public.orders%rowtype;
  source_catalog public.factory_model_catalog%rowtype;
  source_request public.factory_client_model_requests%rowtype;
  target_order public.orders%rowtype;
  target_catalog public.factory_model_catalog%rowtype;
  selected_customer_id uuid;
  target_order_id uuid;
  target_catalog_id uuid;
  target_customer_id uuid;
  target_client_id uuid;
  source_model_name text;
  source_client_model_code text;
  source_model_image_url text;
  source_colors text := '';
  source_color_names jsonb := '{}'::jsonb;
  source_sizes text := '';
  source_color_size_distribution jsonb := '{"colors":[]}'::jsonb;
  source_work_stages text[] := array['cutting', 'sewing', 'finishing']::text[];
  source_production_type text := 'full_cutting';
  source_pricing_mode text := 'total';
  source_stage_prices jsonb := '{}'::jsonb;
  source_price_per_piece numeric(12, 2) := 0;
  repeated_quantity integer := 0;
  previous_family_quantity integer := 0;
  new_order_id uuid;
  family_quantity integer := 0;
  resolved_model_code text;
begin
  if not public.is_active_factory_admin() then
    raise exception 'Only active admins can merge client models.';
  end if;
  if requested_source_type not in ('order', 'catalog', 'request')
     or requested_target_type not in ('order', 'catalog')
     or requested_source_id is null
     or requested_target_id is null
     or length(coalesce(requested_source_model_image_url, '')) > 2000 then
    raise exception 'Choose a valid pending model and original model.';
  end if;

  if requested_target_type = 'order' then
    select * into target_order
    from public.orders
    where id = requested_target_id
    for update;
    if not found then
      raise exception 'The selected original order no longer exists.';
    end if;
    if target_order.parent_order_id is not null then
      select * into target_order
      from public.orders
      where id = target_order.parent_order_id
      for update;
      if not found then
        raise exception 'The selected original model has no valid root order.';
      end if;
    end if;
    if target_order.archived_at is not null or target_order.workflow_archived_at is not null then
      raise exception 'An archived model cannot be used as the merge target.';
    end if;
    target_order_id := target_order.id;
    target_catalog_id := target_order.factory_model_catalog_id;
    target_client_id := target_order.client_id;
    target_customer_id := target_order.customer_id;
    selected_customer_id := target_order.customer_id;
    source_model_name := coalesce(target_order.model_name, target_order.model_number, '');
    source_client_model_code := coalesce(target_order.client_model_code, '');
    source_model_image_url := coalesce(target_order.model_image_url, '');
    source_colors := coalesce(target_order.colors, '');
    source_color_names := coalesce(target_order.color_names, '{}'::jsonb);
    source_sizes := coalesce(target_order.sizes, '');
    source_color_size_distribution := coalesce(target_order.color_size_distribution, '{"colors":[]}'::jsonb);
    source_work_stages := coalesce(target_order.work_stages, source_work_stages);
    source_production_type := coalesce(target_order.production_type, source_production_type);
    source_pricing_mode := coalesce(target_order.pricing_mode, source_pricing_mode);
    source_stage_prices := coalesce(target_order.stage_prices, '{}'::jsonb);
    source_price_per_piece := coalesce(target_order.price_per_piece, 0);
    select coalesce(sum(factory_order.total_pieces), 0)::integer
      into previous_family_quantity
    from public.orders as factory_order
    where factory_order.id = target_order_id
       or factory_order.parent_order_id = target_order_id
       or (target_catalog_id is not null and factory_order.factory_model_catalog_id = target_catalog_id);
  else
    select * into target_catalog
    from public.factory_model_catalog
    where id = requested_target_id
      and archived_at is null
    for update;
    if not found then
      raise exception 'The selected original catalog model no longer exists.';
    end if;
    target_catalog_id := target_catalog.id;
    target_customer_id := target_catalog.customer_id;
    selected_customer_id := target_catalog.customer_id;
    source_model_name := target_catalog.model_name;
    source_client_model_code := target_catalog.client_model_code;
    source_model_image_url := target_catalog.model_image_url;
    select user_id into target_client_id
    from public.factory_clients
    where id = target_customer_id;
    if not found then
      raise exception 'The original client profile no longer exists.';
    end if;
    select coalesce(sum(factory_order.total_pieces), 0)::integer
      into previous_family_quantity
    from public.orders as factory_order
    where factory_order.factory_model_catalog_id = target_catalog_id;
  end if;

  if requested_source_type = 'order' then
    select * into source_order
    from public.orders
    where id = requested_source_id
    for update;
    if not found then
      raise exception 'The pending order no longer exists.';
    end if;
    if source_order.customer_id is distinct from selected_customer_id
       or (requested_target_type = 'order' and coalesce(source_order.parent_order_id, source_order.id) = target_order_id)
       or source_order.parent_order_id is not null
       or exists (
         select 1 from public.orders as existing_repeat
         where existing_repeat.parent_order_id = source_order.id
       )
       or source_order.archived_at is not null
       or source_order.workflow_archived_at is not null
       or source_order.status not in ('', 'pending', 'قيد الانتظار', 'معلق', 'تحت الإنشاء')
       or source_order.delivered_pieces > 0
       or exists (
         select 1 from public.factory_cutting_stories as story
         where story.source_order_id = source_order.id
            or story.approved_order_id = source_order.id
       )
       or exists (
         select 1 from public.production_stages as stage
         where stage.order_id = source_order.id
           and lower(stage.stage_name) in ('cutting', 'قص', 'تقطيع')
           and (
             coalesce(stage.completed_quantity, 0) > 0
             or lower(coalesce(stage.status, '')) not in
               ('', 'pending', 'قيد الانتظار', 'معلق', 'بانتظار', 'not_started', 'لم يبدأ', 'في الانتظار')
           )
       )
       or exists (
         select 1 from public.factory_deliveries as delivery
         where delivery.order_id = source_order.id
       ) then
      raise exception 'Only an uncut, undelivered pending model can be merged as a repeat.';
    end if;
    selected_customer_id := source_order.customer_id;
    repeated_quantity := source_order.total_pieces;

    update public.orders
    set parent_order_id = target_order_id,
        factory_model_catalog_id = target_catalog_id,
        model_serial = case when target_catalog_id is null then
          (select model_serial from public.orders where id = target_order_id)
          else null end
    where id = source_order.id;

  elsif requested_source_type = 'catalog' then
    select * into source_catalog
    from public.factory_model_catalog
    where id = requested_source_id
      and archived_at is null
    for update;
    if not found then
      raise exception 'The pending catalog model no longer exists.';
    end if;
    if source_catalog.customer_id is distinct from selected_customer_id
       or (requested_target_type = 'catalog' and source_catalog.id = target_catalog_id)
       or exists (
         select 1 from public.factory_cutting_stories as story
         where story.catalog_model_id = source_catalog.id
       ) then
      raise exception 'This catalog model cannot be merged into the selected original model.';
    end if;
    update public.factory_cutting_requests
    set source_order_id = target_order_id,
        catalog_model_id = target_catalog_id
    where catalog_model_id = source_catalog.id;
    update public.factory_model_catalog
    set archived_at = now(),
        merged_into_order_id = target_order_id,
        merged_into_catalog_model_id = target_catalog_id,
        merged_at = now()
    where id = source_catalog.id;

  else
    select * into source_request
    from public.factory_client_model_requests
    where id = requested_source_id
      and status = 'pending'
    for update;
    if not found then
      raise exception 'The pending client model request no longer exists or was already reviewed.';
    end if;
    if source_request.image_path is not null
       and length(trim(coalesce(requested_source_model_image_url, ''))) = 0 then
      raise exception 'The pending model image could not be preserved. Refresh the client profile and try again.';
    end if;
    select client.id, client.user_id
      into selected_customer_id, target_client_id
    from public.factory_clients as client
    where client.id = source_request.client_id
    for key share;
    if not found or selected_customer_id is distinct from target_customer_id then
      raise exception 'The pending request and original model must belong to the same client.';
    end if;
    source_model_name := coalesce(nullif(trim(source_request.model_name), ''), source_model_name);
    source_client_model_code := coalesce(nullif(trim(source_request.model_number), ''), source_client_model_code);
    source_model_image_url := coalesce(nullif(trim(requested_source_model_image_url), ''), source_model_image_url);
    repeated_quantity := coalesce(source_request.quantity, 0);
    if repeated_quantity > 0 then
      insert into public.orders (
        client_id, customer_id, model_name, model_number, parent_order_id,
        factory_model_catalog_id, client_model_code, sender_name,
        original_total_pieces, total_pieces, colors, color_names, sizes,
        price_per_piece, model_image_url, priority, production_type,
        work_stages, pricing_mode, stage_prices, color_size_distribution, status
      )
      values (
        target_client_id, selected_customer_id, source_model_name,
        coalesce(nullif(trim(source_request.model_number), ''), target_order.model_number, ''), target_order_id,
        target_catalog_id, source_client_model_code, 'دمج طلب تكرار',
        repeated_quantity, repeated_quantity, source_colors, source_color_names,
        source_sizes, source_price_per_piece, source_model_image_url, 'عادي',
        source_production_type, source_work_stages, source_pricing_mode,
        source_stage_prices, source_color_size_distribution, 'قيد الانتظار'
      )
      returning id, factory_model_code into new_order_id, resolved_model_code;
    end if;
    update public.factory_client_model_requests
    set status = 'merged',
        merged_into_order_id = coalesce(new_order_id, target_order_id),
        merged_into_catalog_model_id = target_catalog_id,
        merged_at = now()
    where id = source_request.id;
  end if;

  if requested_target_type = 'catalog' then
    select coalesce(sum(factory_order.total_pieces), 0)::integer
      into family_quantity
    from public.orders as factory_order
    where factory_order.factory_model_catalog_id = target_catalog_id;
  else
    select coalesce(sum(factory_order.total_pieces), 0)::integer
      into family_quantity
    from public.orders as factory_order
    where factory_order.id = target_order_id
       or factory_order.parent_order_id = target_order_id
       or (target_catalog_id is not null and factory_order.factory_model_catalog_id = target_catalog_id);
  end if;

  return jsonb_build_object(
    'merged_order_id', new_order_id,
    'target_order_id', target_order_id,
    'target_catalog_model_id', target_catalog_id,
    'previous_family_quantity', previous_family_quantity,
    'repeated_quantity', repeated_quantity,
    'new_family_quantity', family_quantity,
    'factory_model_code', coalesce(resolved_model_code, target_order.factory_model_code, target_catalog.factory_model_code)
  );
end;
$$;

revoke all on function public.admin_merge_factory_client_model(text, uuid, text, uuid, text) from public, anon, authenticated;
grant execute on function public.admin_merge_factory_client_model(text, uuid, text, uuid, text) to authenticated;

notify pgrst, 'reload schema';