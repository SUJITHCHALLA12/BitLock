-- BitLock zero-knowledge cloud layer (Phase 4) — Supabase schema.
--
-- Run this whole file once in the Supabase SQL Editor (see SETUP.md).
-- It is written to be re-runnable: every object is created with
-- IF NOT EXISTS / OR REPLACE / DROP POLICY IF EXISTS guards.
--
-- THE MODEL (DECISIONS #1, #11, #16)
--   * The server only ever stores ciphertext: BitLock container
--     bytes and encrypted share packages, exactly as the app's
--     existing format produces them. No plaintext, no passwords,
--     no keys, and no plaintext file metadata are ever sent.
--   * Server-side metadata is limited to opaque IDs, byte sizes,
--     and timestamps — plus, for vault backups, the on-disk
--     container file name, which is itself an opaque random ID
--     (or the literal verifier name `vault.bitlock`).
--   * Vault rows are visible only to their owner (RLS).
--   * A share package can be fetched by a recipient who is not the
--     owner only through the fetch_share_object RPC, which checks
--     the object id against SHA-256(relay credential) — the
--     credential itself is never stored or sent to the database.
--
-- OBJECT LAYOUT in the private `ciphertext` bucket:
--   <owner-uid>/vault.bitlock            vault verifier container
--   <owner-uid>/<container-id>.bitlock   one backed-up vault file
--   share/<sha256-hex>.bitlock           one uploaded share package

-- =====================================================================
-- 1. Index table
-- =====================================================================

create table if not exists public.ciphertext_objects (
  id            uuid primary key,
  owner_id      uuid not null references auth.users (id) on delete cascade,
  kind          text not null check (kind in ('vault', 'share')),
  -- Vault backups only: the local container file name (opaque).
  label         text,
  size_bytes    bigint not null check (size_bytes >= 0),
  -- Share packages only: SHA-256 hex of the relay credential.
  verifier_hash text,
  -- Share packages only: mirrors the grant's expiry, when set.
  expires_at    timestamptz,
  -- Share packages only: set by the owner to stop further fetches.
  revoked       boolean not null default false,
  created_at    timestamptz not null default now(),
  updated_at    timestamptz not null default now(),
  constraint ciphertext_objects_kind_fields check (
    (kind = 'vault' and label is not null and verifier_hash is null)
    or
    (kind = 'share' and label is null and verifier_hash is not null)
  ),
  constraint ciphertext_objects_verifier_shape check (
    verifier_hash is null or verifier_hash ~ '^[0-9a-f]{64}$'
  )
);

-- One index row per backed-up container per owner.
create unique index if not exists ciphertext_objects_vault_label_key
  on public.ciphertext_objects (owner_id, label)
  where kind = 'vault';

-- One index row per uploaded share package.
create unique index if not exists ciphertext_objects_share_verifier_key
  on public.ciphertext_objects (verifier_hash)
  where kind = 'share';

create index if not exists ciphertext_objects_owner_kind_idx
  on public.ciphertext_objects (owner_id, kind, created_at desc);

-- Keep updated_at honest on every update.
create or replace function public.touch_ciphertext_objects()
returns trigger
language plpgsql
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists ciphertext_objects_touch on public.ciphertext_objects;
create trigger ciphertext_objects_touch
  before update on public.ciphertext_objects
  for each row execute function public.touch_ciphertext_objects();

-- =====================================================================
-- 2. Row Level Security — owners see only their own rows.
--    There is deliberately NO policy for non-owners: recipients
--    reach share packages only through fetch_share_object below.
-- =====================================================================

alter table public.ciphertext_objects enable row level security;

grant select, insert, update, delete
  on public.ciphertext_objects to authenticated;

drop policy if exists ciphertext_objects_select_own on public.ciphertext_objects;
create policy ciphertext_objects_select_own
  on public.ciphertext_objects for select to authenticated
  using (owner_id = auth.uid());

drop policy if exists ciphertext_objects_insert_own on public.ciphertext_objects;
create policy ciphertext_objects_insert_own
  on public.ciphertext_objects for insert to authenticated
  with check (owner_id = auth.uid());

drop policy if exists ciphertext_objects_update_own on public.ciphertext_objects;
create policy ciphertext_objects_update_own
  on public.ciphertext_objects for update to authenticated
  using (owner_id = auth.uid())
  with check (owner_id = auth.uid());

drop policy if exists ciphertext_objects_delete_own on public.ciphertext_objects;
create policy ciphertext_objects_delete_own
  on public.ciphertext_objects for delete to authenticated
  using (owner_id = auth.uid());

-- =====================================================================
-- 3. Share fetch RPC (security definer).
--
--    Why this does not weaken the vault model: the function is the
--    single narrow gate for non-owners. It returns only the storage
--    path and size of ONE share object, and only when the caller
--    presents both the object id and the SHA-256 of its relay
--    credential, and the share is neither revoked nor expired.
--    What it hands out is still a Phase 3 encrypted container:
--    opening it needs the share credential itself, which is never
--    stored server-side. Losing or leaking a verifier hash exposes
--    ciphertext, never plaintext or keys.
-- =====================================================================

create or replace function public.fetch_share_object(
  p_object_id uuid,
  p_verifier_hash text
)
returns table (storage_path text, size_bytes bigint)
language sql
security definer
set search_path = public
as $$
  select 'share/' || o.verifier_hash || '.bitlock' as storage_path,
         o.size_bytes
  from public.ciphertext_objects o
  where o.id = p_object_id
    and o.kind = 'share'
    and o.verifier_hash = p_verifier_hash
    and o.revoked = false
    and (o.expires_at is null or o.expires_at > now());
$$;

revoke all on function public.fetch_share_object(uuid, text) from public;
grant execute on function public.fetch_share_object(uuid, text) to authenticated;

-- =====================================================================
-- 4. Storage bucket (private) and its policies.
-- =====================================================================

-- The upsert is deliberately corrective, not create-if-missing:
-- a bucket created by hand in the dashboard before this script
-- first ran (the go-live sequence did exactly that) could exist
-- with public = true, and `on conflict do nothing` would have
-- left it public forever. Re-running this file must force the
-- bucket private. Verified live 2026-12-06: an unauthenticated
-- GET of an object through the public endpoint is refused.
insert into storage.buckets (id, name, public)
values ('ciphertext', 'ciphertext', false)
on conflict (id) do update set public = false;

-- NOTE on file size: uploads are limited by the project's storage
-- file-size limit (50 MiB per file on the default configuration).
-- Vault containers larger than the limit fail their backup upload
-- until the limit is raised in the dashboard — see SETUP.md.

-- 4a. Owner folder: an authenticated user can do anything with
--     objects whose first path segment is their own user id, and
--     nothing with anyone else's. This covers vault backups.
drop policy if exists ciphertext_owner_folder on storage.objects;
create policy ciphertext_owner_folder
  on storage.objects for all to authenticated
  using (
    bucket_id = 'ciphertext'
    and (storage.foldername(name))[1] = auth.uid()::text
  )
  with check (
    bucket_id = 'ciphertext'
    and (storage.foldername(name))[1] = auth.uid()::text
  );

-- 4b. Share uploads: any signed-in install may create a share
--     object, but only under the capability name shape
--     share/<64 lowercase hex>.bitlock. Inserts only — share
--     objects are immutable; re-uploading the same package is a
--     no-op conflict the app already handles.
drop policy if exists ciphertext_share_insert on storage.objects;
create policy ciphertext_share_insert
  on storage.objects for insert to authenticated
  with check (
    bucket_id = 'ciphertext'
    and name ~ '^share/[0-9a-f]{64}\.bitlock$'
  );

-- 4c. Share reads: any signed-in install may read objects under
--     share/. The object name is the capability: it is the SHA-256
--     of a 256-bit random credential, unguessable and never listed
--     in any row a non-owner can see.
--
--     DOCUMENTED LIMIT: Supabase storage policies cannot tell
--     "list" apart from "get" — both are SELECT. A signed-in user
--     who lists the share/ folder could therefore harvest object
--     names and download the matching ciphertext packages. The
--     packages stay encrypted under the share credential (the
--     preimage of the name), so the exposure is ciphertext only.
--     This residual risk is accepted and recorded in DECISIONS #16;
--     it is the same trust shape as a signed URL, with a longer
--     lifetime, and it is why share expiry and revocation exist.
drop policy if exists ciphertext_share_read on storage.objects;
create policy ciphertext_share_read
  on storage.objects for select to authenticated
  using (
    bucket_id = 'ciphertext'
    and (storage.foldername(name))[1] = 'share'
  );

-- 4d. Share cleanup: the owner of a share row may delete its
--     object (used when a grant is revoked). The subquery runs
--     under the caller's own RLS view of ciphertext_objects, so it
--     can only ever match the caller's own rows.
drop policy if exists ciphertext_share_delete_own on storage.objects;
create policy ciphertext_share_delete_own
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'ciphertext'
    and exists (
      select 1
      from public.ciphertext_objects o
      where o.owner_id = auth.uid()
        and o.kind = 'share'
        and name = 'share/' || o.verifier_hash || '.bitlock'
    )
  );
