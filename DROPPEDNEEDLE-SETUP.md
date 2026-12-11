# DroppedNeedle — next steps & why

Operator notes for the music server at **https://music.ftoralesacosta.me**.
Technical runbook lives in [`droppedneedle/README.md`](droppedneedle/README.md); this file is the
"what do I do now, and why" version.

Goal: **Authelia is the only login.** You bootstrap one admin, switch on SSO, and everyone else
just signs in with Authelia — no per-person DroppedNeedle account or password. Family members are
made **Trusted**, so their requests start immediately (no approval queue) and the day-to-day
operational load on you is ~zero.

---

## status: what's already done

| Piece | State |
|---|---|
| `droppedneedle` container | ✅ running, healthy (`http://droppedneedle:8688` on `proxy-net`) |
| Cloudflare DNS `music.ftoralesacosta.me` | ✅ created (A, proxied → home IP) |
| NPM proxy host `music.` → `droppedneedle:8688` | ✅ created by you (no Authelia gate: the app does its own login) |
| Authelia OIDC client `droppedneedle` | ✅ live (policy `approved` = admin/family/friends) |
| slskd | ✅ repointed to `/mnt/media/slskd`; healthy, logged into Soulseek, VPN port adopted |
| Lidarr | ✅ removed (config kept at `${DOCKERDIR}/lidarr`) |
| Backups | ✅ `backup/backup.sh` now stages `droppedneedle`, no longer Lidarr |

End-to-end already verified: `https://music.ftoralesacosta.me/health` returns `{"status":"ok"}`.

---

## next steps (in the browser)

Open **https://music.ftoralesacosta.me**.

### 1. Create the admin account (one time — see "why" below)
First page is **Admin Account**. Create it once. **Set its email to your Authelia email**, so your
first Authelia sign-in links to this same admin account and you stay admin.
Keep a strong local password (12+ chars): this is your **breakglass**.

### 2. Add the library
**Settings → Library → Add root**: `/data/Music` → save → **Scan for changes**.
Scanning only reads/identifies; it does not rename or retag.

### 3. Connect slskd
**Settings → Download Client → slskd**:
- URL: `http://vpn-gateway:5030`
- API key: the `SLSKD_API_KEY` value from `~/HomeLab/.env` (see `.env.example`)
- **Test connection** → Save → flip the client **on**.

### 4. Turn on SSO
**Settings → Security**:
- Issuer: `https://auth.ftoralesacosta.me`
- Client ID: `droppedneedle`
- Client secret: the `DROPPEDNEEDLE_OIDC_CLIENT_SECRET` value from `~/HomeLab/.env`
- Redirect URI: `https://music.ftoralesacosta.me/api/v3/auth/oidc/callback`
- **Test** → switch it **on** → Save
- Then turn on **"Go straight to SSO"** so the login page forces Authelia.

### 5. Add your artists
Search / Discover → **Follow**. (No Lidarr import — adding them fresh.)

### 6. (optional) hand it to the family
Send them one line: *"Go to https://music.ftoralesacosta.me and sign in with your normal login."*
On their first Authelia sign-in DroppedNeedle **auto-creates their account**.
Then make each **Trusted** (see below) — the only per-person action, done once.

> Tell me when SSO "Test" is green and I'll optionally set `ALLOW_PASSWORD_LOGIN=false` so no
> password path exists at all (Authelia becomes the only way in).

---

## why an admin account first

Authelia proves **who** someone is. DroppedNeedle is a multi-user app that still needs **an account
with a role** to hang the request queue, per-user playlists, library permissions and app passwords
on. So it needs at least one Admin — but only **one**, and only to bootstrap:

1. **Chicken-and-egg.** OIDC is configured *inside* DroppedNeedle (Settings → Security) and stored
   in its database. There is **no environment variable to pre-seed OIDC** — the container env is
   only basics (PUID/PGID, PORT, `TRUSTED_PROXY_IPS`, …). So you must already be signed in as an
   admin before you can switch SSO on. Hence the first account is always Admin, "whichever way it
   signs in".
2. **Breakglass.** If Authelia is ever down, an SSO-only admin is locked out. The local admin
   password is your way back in (same idea as `authelia/jellyfin-breakglass.sh`). It is *not* a
   second login for anyone else.

Once SSO + "Go straight to SSO" are on, that password is never used day-to-day — and can even be
turned off entirely (next section).

---

## how other users join (no separate accounts to manage)

The docs: *"Later accounts are created by an admin **or automatically on first Jellyfin, Plex, or
OIDC sign-in** (all start as User)."* So:

- A person opens `music.ftoralesacosta.me` → bounced to **Authelia** (your one login, 2FA) → back
  to DroppedNeedle, which **auto-creates** their account and signs them in.
- They never set a DroppedNeedle password or register anywhere.
- Each person still gets an internal DroppedNeedle *account object* (for their role and their
  request history) — but it is created for them and has no separate credential.

**Who may even reach the login** is decided by **Authelia**, not DroppedNeedle: the client uses
policy `approved` = **admin, family, friends**. Everyone else is refused at Authelia.

### Roles

| Role | Requests | Admin powers |
|---|---|---|
| **Admin** | start immediately | everything (users, settings) |
| **Trusted** | start immediately | library curation (edits, matches, review queue, removals) — **no settings/users** |
| **User** | wait for **your approval** | nothing admin-side |

New SSO users land as **User** (approval queue). Since you want family **Trusted**:

- **Lowest effort:** let someone sign in once, then Settings → Users → set their role to **Trusted**.
  One click, once, per person.
- **Zero clicks after:** pre-create the account under Settings → Users with their email and role
  **Trusted**; their first Authelia sign-in then links to it (Authelia asserts a verified email).
  Do this if you know their Authelia emails.

After that, you never touch it again for that person.

---

## operating model (minimal overhead)

- **Updates:** `docker compose pull droppedneedle && docker compose up -d droppedneedle`. It
  snapshots its database before any schema change.
- **Backups:** nightly via `backup/backup.sh` (stages `${DOCKERDIR}/droppedneedle`). Keep
  `config/data_enc.key` — it seals stored secrets.
- **Scans/tasks:** run inside the app on their own schedule (Settings → Library).
- **No per-user work:** accounts self-provision; roles are set once.

---

## optional hardening: no password path at all

To make Authelia the literal only way in, add to the `droppedneedle` service in `docker-compose.yml`:

```yaml
      - ALLOW_PASSWORD_LOGIN=false
```

Then the sign-in page offers only SSO and passwords can't be set or recovered.
**Caveat:** if Authelia breaks you must restart the container without that line to get back in
(the first-admin bootstrap still works). Say the word and I'll add it after your SSO login works.

To instead limit SSO to **admin + family only** (drop friends), I can re-issue the Authelia client
with policy `media` in one command.

---

## loose ends

- **Dead Lidarr leftovers** (harmless, optional to remove):
  - NPM host `lidarr.ftoralesacosta.me` — delete it in the NPM UI, or
    `nginx-proxy-manager/add-host.sh --delete lidarr.ftoralesacosta.me` (prompts for the NPM password).
  - Two `lidarr.ftoralesacosta.me` lines in `authelia/configuration.yml` under `access_control`
    (that file is secret-guarded; remove by hand and `docker restart authelia`).
- **Lidarr config** is kept at `${DOCKERDIR}/lidarr`; delete it once you're sure you don't want it.

---

## quick reference

| Thing | Value |
|---|---|
| App URL | `https://music.ftoralesacosta.me` |
| Health | `GET /health` → `{"status":"ok"}` |
| Authelia issuer | `https://auth.ftoralesacosta.me` |
| OIDC client | `droppedneedle` (`DROPPEDNEEDLE_OIDC_CLIENT_SECRET` in `~/HomeLab/.env`) |
| Redirect URI | `https://music.ftoralesacosta.me/api/v3/auth/oidc/callback` |
| Library root (in container) | `/data/Music` (host `/mnt/media/Music`) |
| slskd completions | `/data/slskd` (host `/mnt/media/slskd`) |
| slskd API | `http://vpn-gateway:5030` (`SLSKD_API_KEY` in `.env`) |
| Add an OIDC client later | `authelia/add-oidc-client.sh <id> <Name> <redirect> [policy]` |

### Troubleshooting

| Symptom | Fix |
|---|---|
| Every save says "403 Origin not allowed" | Proxy headers / public address — see `droppedneedle/README.md`; our NPM setup already forwards `Host`. |
| Downloads finish in slskd but never import | `SLSKD_DOWNLOADS_PATH` must be exactly `/data/slskd` and writable; check the Download Client page. |
| SSO button missing | OIDC not enabled, or issuer/redirect mismatch — recheck Settings → Security. |
| Can't get in at all | Host-only recovery: `docker compose stop droppedneedle && docker compose run --rm droppedneedle droppedneedle-tool recovery-code USERNAME && docker compose up -d droppedneedle`. |
