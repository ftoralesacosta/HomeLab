# DroppedNeedle (music)

Self-hosted **music requests, discovery, library and player** — https://music.ftoralesacosta.me.
It **replaced Lidarr**: it keeps its own library engine (scan, tag, fingerprint, organize),
has a request + approval queue for other people, and a web player. It never joins a P2P
network itself: it drives the **slskd** you already run over slskd's HTTP API and files the
finished downloads into the music library. Subsonic and Jellyfin apps (Symfonium, Finamp,
Feishin…) can play the same library.

- Image: `droppedneedle/droppedneedle:latest` (AGPL-3.0, currently v3.1.x). Pin a version tag
  such as `:v3.1.0` in compose instead of `:latest` if you prefer no surprise updates.
- Compose service `droppedneedle`: on `proxy-net` only (no host port); NPM proxies
  `music.ftoralesacosta.me` → `droppedneedle:8688`. The NPM host has the Authelia
  **gate** (`access_control` rule for `music.`: admin, family, friends, 2FA), and inside it the app
  logs users in with **OIDC via Authelia** (client `droppedneedle`, "Go straight to SSO" on).
- Scripted admin work: `dn-login.sh` stores a Bearer session in `~/.config/droppedneedle/session`
  (`dn-login.sh --logout` revokes it); the API spec is at `/openapi.json`.
  `acoustid-check.sh` tests AcoustID keys (the app has no test button and only shows them masked).

## Paths

| Host | In container | What |
|---|---|---|
| `${DOCKERDIR}/droppedneedle/config` | `/app/config` | `data_enc.key` — keep it, it seals stored secrets |
| `${DOCKERDIR}/droppedneedle/cache` | `/app/cache` | database, its backups, cover/metadata cache |
| `${DOCKERDIR}/droppedneedle/plugins` | `/app/plugins` | installed plugins |
| `${DOCKERDIR}/droppedneedle/imports` | `/app/imports` | drop-import uploads waiting for a match |
| `/mnt/media` | `/data` | shared parent: library `/data/Music` **and** completions `/data/slskd` |
| `/mnt/media/Music` | `/data/Music` | the library (also mounted read-only into slskd to share) |
| `/mnt/media/slskd` | `/data/slskd` (slskd: `/downloads`) | slskd's finished downloads |

One `/data` mount on purpose: the library and slskd's completions are the same filesystem, so a
finished download is **moved** into the library, not copied across disks. The upshot is that
DroppedNeedle can see all of `/mnt/media`; it only reads/writes the paths you configure under
Settings → Library.

`slskd` is reached at `http://vpn-gateway:5030` (it shares gluetun's namespace) with the API key
in `.env` (`SLSKD_API_KEY`). Its own login is off — Authelia/NPM is the only login.

## Uploading music (the limits)

The web "drop import" (`POST /api/v3/import/uploads`) takes audio files or `.zip` archives,
**at most 25 per drop and 8 GB in all**. Two proxies sit in front of it, and each caps the body
size differently:

- **Cloudflare** (public `music.ftoralesacosta.me` is proxied) rejects request bodies over
  **100 MB** with a `413`, before the request ever reaches NPM. The app reports that as
  *"A proxy refused the upload as too large. Raise its upload limit."* — and it is the one limit
  that cannot be raised on a non-Enterprise Cloudflare plan.
- **NPM** raises the limit for this one host: host 28's Advanced config is
  `client_max_body_size 9g;` + `include /snippets/authelia.conf;`, which covers the app's 8 GB.
  The 2000m default in `/etc/nginx/nginx.conf` stays for every other host.

So **at home** the router's DNS sends `music.ftoralesacosta.me` → 192.168.4.51, uploads hit NPM
directly and can reach the full 8 GB. **Away from home** the 100 MB Cloudflare cap still applies;
for a big batch, copy the music to the server instead of uploading it (below).

Reproduce this host's Advanced config with:

```bash
nginx-proxy-manager/add-host.sh music.ftoralesacosta.me droppedneedle:8688 --update \
  --advanced 'client_max_body_size 9g;
include /snippets/authelia.conf;'
```

### Big batches: the import folder

`Settings → Library → import folder` watches an absolute server path (e.g. `/data/import` =
host `/mnt/media/import`) and imports music copied there, then empties it. Because it reads the
filesystem, it has no HTTP, Cloudflare or drop-size limit — the way to ingest a real library.
It must not overlap the library (`/data/Music`), the download client or the app folders.

### WAV files carry no tags

DroppedNeedle cannot write tags into `.wav` files — it says so per file: *"Tags cannot be
written to WAV files, so only the file's path is managed."* Untagged WAVs still import and
match an album fine, but with no tags to store the app shows **filename-derived titles** and
track number `0`, and any tag write is a no-op. So a WAV drop is filed by path only; it never
gets `title`/`artist`/`track` tags.

To get proper tags, supply a taggable format — transcode lossless WAV → FLAC first:

```bash
# in the droppedneedle (or jellyfin) container, as uid 1000
ffmpeg -i in.wav -map_metadata -1 -c:a flac -compression_level 8 \
  -metadata TITLE="…" -metadata ARTIST="…" -metadata ALBUM="…" \
  -metadata TRACKNUMBER=… -metadata MUSICBRAINZ_ALBUMID="…" out.flac
```

DroppedNeedle accepts FLAC tags (and embeds cover art). Note the app image's `ffmpeg` is a
**minimal** build with no image support — when you also need to embed cover art, use the
jellyfin container's full build, `/usr/lib/jellyfin-ffmpeg/ffmpeg`.

## One-time setup (live steps)

The repo already has the compose service, `.env.example`, the Authelia OIDC client template and
backup entry. These steps are the live part; run them in `~/HomeLab`.

### 1. Folders (done)

`/mnt/media/slskd` and `${DOCKERDIR}/droppedneedle/{config,cache,plugins,imports}` exist and are
owned by `1000:1000`. (`.volumes` is root-owned; recreate with a throwaway root container if lost —
do **not** use `sudo install` if you want them `1000:1000`.)

### 2. Authelia OIDC client

One step: the helper generates the secret and its PBKDF2 digest, inserts the client into
`authelia/configuration.yml`, records the secret in `.env` as
`DROPPEDNEEDLE_OIDC_CLIENT_SECRET`, validates the config and restarts Authelia.

```bash
cd ~/HomeLab
authelia/add-oidc-client.sh droppedneedle DroppedNeedle \
  https://music.ftoralesacosta.me/api/v3/auth/oidc/callback approved
```

It prints the client secret once at the end — that is what you paste into the app in step 4.
`approved` lets **admin, family and friends** in; pass `media` instead for admin+family only
(and change `authorization_policy` in `authelia/configuration.example.yml` to match).
`--dry-run` previews without changing anything. The plaintext secret also lands in `.env`
(mode 600); the PBKDF2 digest — never the secret — is what Authelia stores.

> A bad `authelia/configuration.yml` stops Authelia at start and locks every app out. The
> helper validates the file *before* restarting, so this is safe to run.

### 3. DNS and reverse proxy

Add a **proxied** `music` A/CNAME record for `ftoralesacosta.me` in Cloudflare (like the other
subdomains), then create the host **behind the gate** (and keep the `music.` rule in Authelia's
`access_control`):

```bash
nginx-proxy-manager/add-host.sh music.ftoralesacosta.me droppedneedle:8688 --authelia
nginx-proxy-manager/add-host.sh --delete lidarr.ftoralesacosta.me   # Lidarr is going away
```

### 4. Start the app

```bash
docker compose up -d droppedneedle
```

Open `https://music.ftoralesacosta.me` (or `ssh -L 8688:droppedneedle:8688`, harder). First run:

1. **Create the admin account** (the first account is always Admin). Keep a local password on
   this one account so you can still get in if Authelia is down.
2. **Settings → Library**: add root `/data/Music`, save, then **Scan for changes**. It only
   reads and identifies, it does not rename or retag anything yet.
3. **Settings → Download Client → slskd**: URL `http://vpn-gateway:5030`, API key = `SLSKD_API_KEY`
   from `.env`, **Test connection**, Save, then **enable** the client.
4. **Settings → Security**: enter issuer `https://auth.ftoralesacosta.me`, client ID
   `droppedneedle`, the secret printed in step 2, and redirect URI
   `https://music.ftoralesacosta.me/api/v3/auth/oidc/callback`. **Test**, switch it on, Save.
   Then turn on "Go straight to SSO". The Authelia client needs
   `token_endpoint_auth_method: client_secret_post` (the app does not send `client_secret_basic`).

### 5. Add your artists

Search / Discover → **Follow**. No Lidarr import: Lidarr is already gone and its artists were
re-added by hand (there were only two). If you ever *do* want the import, the app has a
Settings → Lidarr Import page that reads a running Lidarr — but it is not part of this setup.

### 6. Lidarr removal and the slskd mount (done)

Lidarr's container is already removed and slskd already uses the shared filesystem:

```bash
docker compose rm -sf lidarr                 # already done; config stays in $DOCKERDIR/lidarr
docker compose up -d slskd                   # already done; /mnt/media/slskd is mounted
```

`slskd` now writes completions to `/mnt/media/slskd` (`SLSKD_DOWNLOADS_DIR=/downloads`), the same
filesystem as the library, so imports are moves not copies. Any in-flight downloads under the old
`/mnt/data/Downloads/slskd` finish there and are ignored; move anything you still want into
`/mnt/media/slskd`. Lidarr's config is kept at `${DOCKERDIR}/lidarr` in case you want it back.

Optional cleanup: `authelia/configuration.yml` still lists `lidarr.ftoralesacosta.me` in
`access_control`. With the NPM host deleted it is a dead rule; remove those lines and restart
Authelia if you want them gone.

## Roles and new users

Logins are Authelia-only: there is no per-person DroppedNeedle account to create. When someone
signs in through Authelia for the first time, DroppedNeedle **auto-provisions** their account (no
password, no registration). Each person still gets an internal account object so roles, their
request history and playlists can hang off it — but they never manage it.

There is **no setting to make SSO-created accounts start as `trusted`** (verified against the
running app: the OIDC settings only cover issuer, client id/secret, scopes and "Go straight to
SSO", and the account-create default is `user`). So a new sign-in lands as `user`, whose requests
wait in the approval queue.

| Role | Requests | Admin powers |
|---|---|---|
| `user` | wait for your approval | none |
| `trusted` | start immediately | library curation only — no settings/users |
| `admin` | start immediately | everything |

Making someone **Trusted** is done in the app's own web UI (no scripts, admin login required):

1. Open the app and go to **Settings → Users** — the account list (including the ones auto-created
   on a first sign-in).
2. Select the person and set their role to **Trusted** (a per-account toggle). One click per
   person, once.

This household wants everyone **Trusted** (no approval queue, minimal admin work), so each new
person is made Trusted this way once, then you never touch them again. Two related options:

- **Reachable only by the right people:** who may even reach the login is decided by **Authelia**
  (the OIDC client policy — `approved` = admin/family/friends), not by DroppedNeedle.
- **Zero-touch first sign-in:** instead of waiting for someone to sign in, **Settings → Users →
  create** the account with their **Authelia email** and role **Trusted**; Authelia asserts a
  verified email, so their first sign-in links into it and they are already Trusted. Admin-side
  creation requires an initial password, so the one-click route above is usually less work.

## Updating / backups

- Update: `docker compose pull droppedneedle && docker compose up -d droppedneedle`. It writes a
  verified database backup before any schema change.
- Backups: `backup/backup.sh` stages `${DOCKERDIR}/droppedneedle` nightly (skipping the
  regenerable `metadata-cache.db`). Keep `config/data_enc.key` with the backups.

## Rollback

```bash
docker compose rm -sf droppedneedle
git checkout docker-compose.yml README.md backup/backup.sh \
  authelia/configuration.example.yml authelia/README.md   # discard the edits
docker compose up -d                                        # Lidarr comes back (config untouched)
# Authelia: remove the client block from authelia/configuration.yml and restart it.
```
