# NodeBB on Railway

A thin wrapper around the official [NodeBB](https://github.com/NodeBB/NodeBB)
image (`ghcr.io/nodebb/nodebb`) that makes it deployable on Railway without any
manual first-run step.

NodeBB is a Node.js forum platform: categories, threaded topics, real-time
posting over websockets, moderation and privilege tooling, a plugin and theme
marketplace, and a REST/Write API.

## Why a wrapper is needed

The official image is close to Railway-ready but leaves four gaps, all of which
are handled in [`entrypoint.sh`](entrypoint.sh):

| Gap | What the entrypoint does |
|---|---|
| NodeBB persists two paths (`/opt/config` and `public/uploads`) and Railway gives a service one volume | Folds both onto subdirectories of the volume and symlinks the image's baked paths at them |
| The image runs as uid 1001 and never chowns a mount; Railway mounts volumes root-owned | Prepares the volume as root, then re-execs itself under `setpriv` as uid 1001 |
| The stock entrypoint `exec`s the installer, so a first boot ends with the container exiting instead of serving | Runs `nodebb setup` non-interactively, then starts the forum in the same boot |
| Configuration is written into `config.json` at install time and frozen there | Exports every setting as an `nconf` environment key, which takes precedence over the file, so a changed domain or rotated password applies on the next deploy |

## Topology

| Service | Public | Notes |
|---|---|---|
| `nodebb` | yes | this repo; volume at `/data` |
| `MongoDB` | no | primary data store |
| `Redis` | no | session store |

MongoDB plus Redis is the split NodeBB Inc. documents and runs itself. Redis is
optional — drop the `REDISHOST`/`REDISPORT`/`REDISPASSWORD` variables and
sessions fall back to MongoDB.

## Variables

Required:

| Variable | Value |
|---|---|
| `MONGO_URL` | `${{MongoDB.MONGO_URL}}` |
| `NODEBB_ADMIN_PASSWORD` | password for the first administrator |
| `PORT` | `4567` |

Recommended:

| Variable | Value |
|---|---|
| `REDISHOST` / `REDISPORT` / `REDISPASSWORD` | `${{Redis.REDISHOST}}` etc. — moves sessions to Redis |
| `NODEBB_SECRET` | session signing key; generated onto the volume when unset |
| `NODEBB_ADMIN_USERNAME` | defaults to `admin` |
| `NODEBB_ADMIN_EMAIL` | defaults to `admin@<public domain>` |

Optional overrides:

| Variable | Effect |
|---|---|
| `NODEBB_URL` | base URL; defaults to `https://$RAILWAY_PUBLIC_DOMAIN`. Set this when attaching a custom domain |
| `NODEBB_DB_NAME` | MongoDB database name, default `nodebb` |
| `NODEBB_MONGO_URL` | a complete MongoDB URI, used verbatim instead of deriving one from `MONGO_URL` |
| `NODEBB_DATABASE` | `mongo` (default), `postgres` or `redis` as the primary store |
| `NODEBB_TRUST_PROXY` | Express `trust proxy` value; the default resolves the client IP from Railway's edge |
| `NODEBB_ADDITIONAL_PLUGINS` | space-separated npm packages installed at boot, e.g. `nodebb-plugin-sso-github` |
| `NODEBB_SUBMIT_PLUGIN_USAGE` | `yes` to send anonymous plugin usage to nbbpm; default `no` |
| `NODEBB_VERSION` | build arg selecting the base image tag, default `4.15` |

## Version

`ghcr.io/nodebb/nodebb:latest` is built from the `master` branch, not from a
release, so the base image is pinned to the current stable minor (`4.15`). That
tag floats across its patch releases, and a moved tag is detected at boot —
the entrypoint compares `install/package.json` against the hash it stored on the
volume and runs `nodebb upgrade` when they differ.

## Persistence

Everything mutable lives under the volume:

```
/data/config/    config.json, package.json + lockfile, secret, upgrade stamps
/data/uploads/   avatars, attachments, category images
```

Plugins installed from the admin panel are written into `/data/config/package.json`,
so they are reinstalled automatically on the next container.

`build/` is deliberately *not* on the volume. NodeBB links each plugin's static
directory into `build/public/plugins/` with a relative symlink, so a `build/`
that lives under `/data` makes every one of those links resolve against `/data`
instead of `/usr/src/app`. The compiled bundles keep loading and only plugin
assets 404 — theme fonts, the markdown stylesheet, the emoji table — which looks
like a broken CDN rather than a misplaced directory. It is derived state, so it
is compiled at boot instead; the pass takes a few seconds.
