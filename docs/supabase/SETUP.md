# BitLock cloud layer — Supabase setup

The cloud layer (Phase 4) is zero-knowledge by design: the server
stores BitLock ciphertext and nothing else — no plaintext, no
passwords, no keys, no plaintext file metadata (DECISIONS #16).
This document is the complete owner-side setup. Until every step
here is done, builds simply report "cloud is not configured in
this build" and everything else in the app works exactly as
before.

Everything in steps 1–6 is **the owner's side**: it needs the
Supabase account and the GitHub repository settings, which no
agent can create on the owner's behalf.

## 1. Create the Supabase project

1. Sign in at https://supabase.com and create a new project (any
   name and region; the free tier is enough to start).
2. Wait for the project to finish provisioning.

## 2. Enable anonymous sign-in

The app never asks for an email or password. Each install signs in
anonymously and gets its own user id; Row Level Security ties
every backup row and object to that id.

1. In the project dashboard: **Authentication → Providers**.
2. Open **Anonymous** and enable it.

Trade-off, stated plainly: backups belong to the anonymous account
held by the install. If the app's data is wiped, that session is
gone and the install can no longer see its backup rows, even
though the ciphertext may still exist server-side. The vault
password still gates all decryption — a leaked session exposes
ciphertext only, never plaintext or keys.

## 3. Create the schema

1. In the dashboard: **SQL Editor → New query**.
2. Paste the whole of [`schema.sql`](schema.sql) and run it.
3. The script is idempotent — running it again is safe. It
   creates:
   - the private storage bucket `ciphertext`,
   - the index table `public.ciphertext_objects` with owner-only
     Row Level Security,
   - the storage policies (owner folder; share capability names),
   - the `fetch_share_object` RPC that recipients use.
4. The bucket line is a corrective upsert: if the bucket was
   created by hand in the dashboard before this script first ran
   and came out **public**, re-running the script forces it
   private. Check under **Storage → ciphertext → Settings** that
   "Public bucket" is off either way — ciphertext must never be
   world-readable, even though it is useless without the keys.

## 4. Check the storage file-size limit

Uploads are limited per file by the project's storage limit
(50 MiB by default). A vault container larger than the limit will
fail its backup upload while smaller ones succeed. If your vault
holds large files, raise the limit under **Storage → Settings**
(or the bucket's file-size limit) to cover your largest container.

## 5. Copy the two public values

Under **Settings → API** you will find:

- **Project URL** — e.g. `https://<project-ref>.supabase.co`
- **anon public key** — the long `eyJ…` key labelled `anon`.

The anon key is a public client key by design; Row Level Security
is the security boundary, not the key. Even so, BitLock never
commits it: it reaches the app only as a build-time define
(step 6). **Never** put the `service_role` key in this repository,
in the app, or in any client build — nothing in BitLock needs it,
and it would bypass every policy above.

## 6. Wire the build

1. In the GitHub repository: **Settings → Secrets and variables →
   Actions → New repository secret**, twice:
   - `SUPABASE_URL` — the Project URL from step 5.
   - `SUPABASE_ANON_KEY` — the anon public key from step 5.
2. Apply the workflow change in
   [`build-apk-dart-define.patch`](build-apk-dart-define.patch)
   (the file explains both ways: `git apply` locally, or the same
   edit in the GitHub web editor). It replaces the single
   `flutter build apk --release` step with one that passes the two
   secrets as `--dart-define` values — and runs the exact old
   command when the secrets are absent, so CI stays green in
   every state.
3. Push anything under `app/` (or run the **Build APK** workflow
   manually). The published APK now carries the cloud config.

For a local development build instead:

```bash
cd app
flutter run \
  --dart-define=SUPABASE_URL=https://<project-ref>.supabase.co \
  --dart-define=SUPABASE_ANON_KEY=<anon public key>
```

## 7. Verify on the device

1. Install the newly built APK (it updates in place; the signing
   is unchanged).
2. Open **Settings → Cloud backup**: it should show the cloud as
   configured (builds without steps 5–6 show "not configured"
   here — that is the honest state, not an error).
3. Turn **Cloud backup & share relay** on. The **Cloud
   connection** line now checks the server immediately: it must
   reach **Connected** (with this install's anonymous account id)
   before anything else can work. If it shows an error instead,
   the error is the diagnosis — "Anonymous sign-in was refused"
   means step 2 is off; a network reason means the phone cannot
   reach the project. Fix and tap **Retry**. (Before v0.2.2 the
   switch alone proved nothing: sign-in waited for the first
   action and no status existed, so an install could look enabled
   while never having connected — the owner's project recorded
   zero accounts ever created under that design.)
4. Tap **Back up now**. The result message reports the container
   count, total size, and time.
5. In the dashboard, **Table Editor → ciphertext_objects** should
   show one `vault` row per container, and **Storage →
   ciphertext** should hold the matching objects under your user
   id's folder. The rows contain only opaque ids, sizes, and
   timestamps — if you ever see a file name or anything readable
   there, that is a bug; report it.
6. For the share relay: create a share, choose **Upload for
   recipient**, and note the share code. On a second install,
   **Received → Fetch with share code** downloads the package,
   and the normal redeem flow opens it.

## How sharing works (plain language)

Sharing has three ways to reach the recipient. In every one of
them the file travels as the same encrypted BitLock package —
nothing anywhere in this section ever moves plaintext.

**The sender** opens a vault file → **Share** and picks the
permission, expiry, and an optional passcode. BitLock creates the
encrypted package and then offers three hand-offs:

1. **The share message** (always available): an https link plus
   the share code as plain text plus one instruction line. Send
   it in any app — the link is tappable because it is https (the
   old `bitlock://` link alone arrived as dead text in messaging
   apps, which is why this changed). The code rides in the link's
   `#` fragment: browsers never send that part to the hosting
   server, and the landing page reads it only on the recipient's
   device. The link is the *key*, not the file — the recipient
   still needs the package itself, via way 2 or way 3. When no
   passcode is set, the code **is** the key: treat the message
   like a secret. With a passcode, the code is only a locator and
   the passcode (shared separately) is what opens the package.
2. **Send the file itself**: "Share file via…" attaches the
   encrypted package to WhatsApp/Telegram/etc. as a document.
   The recipient taps it, chooses BitLock, and lands on the
   Received tab with the package already selected — they enter
   the code or passcode and tap Redeem.
3. **Upload for recipient** (cloud relay, this document's
   layer): the encrypted package is uploaded to the `ciphertext`
   bucket under the name `share/<sha256-of-the-credential>`, with
   one index row recording the opaque object id, the size, the
   expiry, and the credential's SHA-256 hash — never the
   credential. The sender gets a share code
   (`<object-id>.<credential>`). For a share *without* a
   passcode the credential in the code is the share token, so
   the code both fetches and opens the package. For a passcode
   share the app generates a separate random download token, so
   a low-entropy passcode hash is never the cloud capability:
   the code only fetches, the passcode still opens.

**The recipient** either opens the package attachment with
BitLock, pastes the link or code on the Received tab, or — for
an uploaded share — pastes the share code under "Fetch with a
share code". Fetching asks the `fetch_share_object` RPC with the
object id and the credential's SHA-256; the RPC returns only the
storage path and size, and only when the share is unrevoked and
unexpired. The package downloads (still encrypted), and the
normal on-device redeem flow opens it: the credential must
authenticate the package's own encryption before anything is
imported into the recipient's vault.

**What the server sees**: ciphertext bytes, opaque ids, sizes,
timestamps, and SHA-256 hashes of credentials. Never a file, a
file name, a password, a passcode, or a key.

**Expiry and revocation**: a share's expiry is mirrored onto its
cloud row, and the fetch RPC stops handing out expired shares.
Revoking a share on the owner's device also marks the cloud row
revoked and deletes the stored object — but a package the
recipient already downloaded or received as a file behaves like
any sent file: it cannot be recalled (DECISIONS #15).

## What is NOT backed up

Deliberately local-only, and never uploaded:

- the audit log (it is not a container; it records entry IDs and
  event names on this device only),
- app settings,
- local share records (grants live on the owner's device, per
  DECISIONS #15; uploading a package does not move the grant).

## Known limits of the cloud layer

- **Revocation**: marking a cloud share revoked stops the RPC
  from handing out its path and the app deletes the stored
  object, but a package a recipient already downloaded behaves
  exactly like a locally sent one (DECISIONS #15): it cannot be
  recalled.
- **Share folder listing**: storage policies cannot distinguish
  listing from downloading, so a signed-in user could enumerate
  share object names and download ciphertext. Object names are
  SHA-256 hashes of 256-bit credentials — the packages remain
  encrypted — and the residual risk is documented in
  `schema.sql` and DECISIONS #16.
- **Anonymous account loss** (step 2): a wiped install loses
  access to its previous backups. Treat cloud backup as a
  convenience copy, not the only copy of a vault you cannot
  afford to lose.
