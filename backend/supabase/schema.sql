-- ============================================================================
--  PlusStore — Supabase Schema (Ad Hoc self-signing distribution)
--  Run this in the Supabase SQL editor as the `postgres` role, or via
--  `supabase db push`. Idempotent: safe to re-run.
--
--  Model: you distribute builds of apps you own. A `device` (UDID) is entitled
--  to a `build` through Apple Ad Hoc provisioning (100 devices / membership
--  year). Signing material is generated per-device from your own developer
--  account and never leaves the edge Worker except to that device.
-- ============================================================================

create extension if not exists "pgcrypto";
create extension if not exists "citext";

-- ---------------------------------------------------------------------------
-- Enums
-- ---------------------------------------------------------------------------
do $$ begin
  create type public.device_status as enum ('pending', 'active', 'suspended', 'expired');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.build_channel as enum ('adhoc', 'testflight', 'abm_custom');
exception when duplicate_object then null; end $$;

do $$ begin
  create type public.source_state as enum ('pending', 'importing', 'ready', 'failed');
exception when duplicate_object then null; end $$;

-- ---------------------------------------------------------------------------
-- admin_users — maps Supabase auth users to store administrators.
-- RLS everywhere else calls public.is_admin().
-- ---------------------------------------------------------------------------
create table if not exists public.admin_users (
  user_id     uuid primary key references auth.users(id) on delete cascade,
  email       citext not null,
  created_at  timestamptz not null default now()
);

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (select 1 from public.admin_users a where a.user_id = auth.uid());
$$;

-- ---------------------------------------------------------------------------
-- apps — catalog entries. One row per app you ship.
-- ---------------------------------------------------------------------------
create table if not exists public.apps (
  id            uuid primary key default gen_random_uuid(),
  slug          text not null unique check (slug ~ '^[a-z0-9][a-z0-9-]{1,62}$'),
  name_ar       text not null,
  name_en       text not null,
  subtitle_ar   text,
  subtitle_en   text,
  bundle_id     text not null check (bundle_id ~ '^[A-Za-z0-9][A-Za-z0-9.-]+$'),
  icon_path     text,                      -- storage path inside the `assets` bucket
  accent_hex    text not null default '#4F8DFD' check (accent_hex ~ '^#[0-9A-Fa-f]{6}$'),
  is_published  boolean not null default false,
  sort_weight   integer not null default 100,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now()
);

create index if not exists apps_published_idx on public.apps (is_published, sort_weight);

-- ---------------------------------------------------------------------------
-- builds — an immutable binary for an app. Ad Hoc IPAs are UNSIGNED payloads;
-- they are signed on-device by PlusStore itself, which is what makes one build
-- serve every entitled device.
-- ---------------------------------------------------------------------------
create table if not exists public.builds (
  id             uuid primary key default gen_random_uuid(),
  app_id         uuid not null references public.apps(id) on delete cascade,
  version        text not null check (version ~ '^[0-9]+(\.[0-9]+){0,3}$'),
  build_number   integer not null check (build_number > 0),
  channel        public.build_channel not null default 'adhoc',
  min_os         text not null default '16.0',
  size_bytes     bigint not null check (size_bytes > 0),
  sha256         text not null check (sha256 ~ '^[0-9a-f]{64}$'),
  object_path    text not null,            -- storage path inside the `payloads` bucket
  release_notes_ar text,
  release_notes_en text,
  is_published   boolean not null default false,
  created_at     timestamptz not null default now(),
  unique (app_id, version, build_number, channel)
);

create index if not exists builds_app_idx on public.builds (app_id, is_published);

-- ---------------------------------------------------------------------------
-- devices — the Ad Hoc device registry. `udid` is what Apple's portal needs;
-- `device_token` is the opaque per-device credential the app presents.
-- The APNs push token is used only for enrolment callbacks.
-- ---------------------------------------------------------------------------
create table if not exists public.devices (
  id              uuid primary key default gen_random_uuid(),
  udid            text not null unique check (udid ~ '^[0-9A-Fa-f]{2,64}$'),
  device_name     text not null default '',
  device_model    text not null default '',
  os_version      text not null default '',
  device_token    text not null unique default encode(gen_random_bytes(32), 'hex'),
  status          public.device_status not null default 'pending',
  note            text,
  last_seen_at    timestamptz,
  expires_at      timestamptz not null default (now() + interval '1 year'),
  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now()
);

create index if not exists devices_status_idx on public.devices (status, expires_at);

-- ---------------------------------------------------------------------------
-- entitlements — which device may install which app. This is the join that
-- replaces "everyone sees every source". A device sees an app only if a row
-- here says so, and only while both the device and the entitlement are live.
-- ---------------------------------------------------------------------------
create table if not exists public.entitlements (
  device_id   uuid not null references public.devices(id) on delete cascade,
  app_id      uuid not null references public.apps(id) on delete cascade,
  granted_at  timestamptz not null default now(),
  revoked_at  timestamptz,
  primary key (device_id, app_id)
);

create index if not exists entitlements_app_idx on public.entitlements (app_id) where revoked_at is null;

-- ---------------------------------------------------------------------------
-- signing_material — per-device .p12 + .mobileprovision produced by the
-- provisioning Worker. Private key bytes are stored encrypted with
-- pgp_sym_encrypt using the SIGNING_MASTER_KEY vault secret, and are only
-- ever decrypted for the single device that owns the row.
-- ---------------------------------------------------------------------------
create table if not exists public.signing_material (
  id                uuid primary key default gen_random_uuid(),
  device_id         uuid not null references public.devices(id) on delete cascade,
  p12_ciphertext    bytea not null,
  prov_ciphertext   bytea not null,
  password_ciphertext bytea not null,
  cert_serial       text not null default '',
  provisioned_udids text[] not null default '{}',
  expires_at        timestamptz not null,
  created_at        timestamptz not null default now()
);

create index if not exists signing_material_device_idx on public.signing_material (device_id, expires_at desc);

-- ---------------------------------------------------------------------------
-- sources — internal upstream registries (a self-hosted E-Sign or AltStore
-- style apps.json you control). NEVER exposed to the client: the Worker
-- imports them and materialises rows into apps/builds. There is no client
-- read policy on this table at all.
-- ---------------------------------------------------------------------------
create table if not exists public.sources (
  id           uuid primary key default gen_random_uuid(),
  label        text not null,
  registry_url text not null,
  state        public.source_state not null default 'pending',
  is_enabled   boolean not null default true,
  last_sync_at timestamptz,
  last_error   text,
  created_at   timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- audit_log — append-only. Every privileged action lands here.
-- ---------------------------------------------------------------------------
create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  actor       text not null,
  action      text not null,
  subject_id  uuid,
  detail      jsonb not null default '{}'::jsonb,
  created_at  timestamptz not null default now()
);

create index if not exists audit_log_created_idx on public.audit_log (created_at desc);

-- ---------------------------------------------------------------------------
-- updated_at trigger
-- ---------------------------------------------------------------------------
create or replace function public.touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at := now();
  return new;
end $$;

do $$ declare t text;
begin
  foreach t in array array['apps','devices'] loop
    execute format('drop trigger if exists %I on public.%I', t || '_touch', t);
    execute format('create trigger %I before update on public.%I
                    for each row execute function public.touch_updated_at()',
                   t || '_touch', t);
  end loop;
end $$;

-- ---------------------------------------------------------------------------
-- RLS: default deny. Admins get full access; devices get a narrow, gated view.
-- ---------------------------------------------------------------------------
alter table public.admin_users      enable row level security;
alter table public.apps             enable row level security;
alter table public.builds           enable row level security;
alter table public.devices          enable row level security;
alter table public.entitlements     enable row level security;
alter table public.signing_material enable row level security;
alter table public.sources          enable row level security;
alter table public.audit_log        enable row level security;

drop policy if exists admin_all_admin_users on public.admin_users;
create policy admin_all_admin_users on public.admin_users
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

do $$ declare t text;
begin
  foreach t in array array['apps','builds','devices','entitlements','signing_material','sources','audit_log'] loop
    execute format('drop policy if exists admin_all_%s on public.%I', t, t);
    execute format('create policy admin_all_%s on public.%I for all to authenticated
                    using (public.is_admin()) with check (public.is_admin())', t, t);
  end loop;
end $$;

-- The device-facing read policies are NOT defined here on purpose: the iOS app
-- never talks to PostgREST with an anon key. It talks to the Worker, which
-- authenticates the device_token and returns a pre-shaped payload. This keeps
-- raw object paths and registry URLs physically out of the client's reach.
-- (See worker.js `handleCatalog`.)

-- ---------------------------------------------------------------------------
-- RPC: resolve a device token -> device row + entitlement count.
-- Called by the Worker with the service role key only.
-- ---------------------------------------------------------------------------
create or replace function public.device_by_token(p_token text)
returns table (
  device_id uuid, udid text, status public.device_status,
  expires_at timestamptz, device_name text
)
language sql
security definer
set search_path = public
as $$
  select d.id, d.udid, d.status, d.expires_at, d.device_name
  from public.devices d
  where d.device_token = p_token
  limit 1;
$$;

revoke all on function public.device_by_token(text) from public, authenticated, anon;

-- ---------------------------------------------------------------------------
-- RPC: catalog for one device. Returns only published builds of entitled apps.
-- Never returns object_path or any upstream URL — the Worker signs URLs.
-- ---------------------------------------------------------------------------
create or replace function public.catalog_for_device(p_token text)
returns table (
  app_id uuid, slug text, name_ar text, name_en text, subtitle_ar text, subtitle_en text,
  icon_path text, accent_hex text, build_id uuid, version text, build_number integer,
  min_os text, size_bytes bigint, release_notes_ar text, release_notes_en text
)
language sql
security definer
set search_path = public
as $$
  select a.id, a.slug, a.name_ar, a.name_en, a.subtitle_ar, a.subtitle_en,
         a.icon_path, a.accent_hex, b.id, b.version, b.build_number,
         b.min_os, b.size_bytes, b.release_notes_ar, b.release_notes_en
  from public.devices d
  join public.entitlements e
    on e.device_id = d.id and e.revoked_at is null
  join public.apps a
    on a.id = e.app_id and a.is_published
  join lateral (
    select * from public.builds b2
    where b2.app_id = a.id and b2.is_published and b2.channel = 'adhoc'
    order by b2.build_number desc limit 1
  ) b on true
  where d.device_token = p_token
    and d.status = 'active'
    and d.expires_at > now();
$$;

revoke all on function public.catalog_for_device(text) from public, authenticated, anon;

-- ---------------------------------------------------------------------------
-- Storage buckets. All private; access is only via short-lived signed URLs
-- minted by the Worker.
-- ---------------------------------------------------------------------------
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values
  ('payloads', 'payloads', false, 524288000, array['application/octet-stream']),
  ('assets',   'assets',   false, 5242880,   array['image/png','image/jpeg']),
  ('profiles', 'profiles', false, 1048576,   array['application/x-apple-aspen-config'])
on conflict (id) do update
  set public = excluded.public,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- No storage policies for anon/authenticated: the Worker uses the service role.
-- Admin console uploads go through the Worker too, so buckets stay closed.
