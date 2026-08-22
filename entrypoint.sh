#!/bin/bash
# NodeBB entrypoint for Railway.
#
# Runs twice: once as root to prepare the volume, then re-execs itself as the
# image's own `nodebb` user (uid 1001) to do everything else.
set -euo pipefail

APP_DIR=/usr/src/app
DATA_DIR="${NODEBB_DATA_DIR:-/data}"
CONFIG_DIR="$DATA_DIR/config"
NODEBB_UID=1001
NODEBB_GID=1001

log() { echo "[railway] $*"; }

# ---------------------------------------------------------------------------
# Phase 1 — root: lay the volume out and drop privileges.
#
# Railway mounts the volume root-owned and gives a service exactly one of them,
# so NodeBB's three persistent paths are folded onto subdirectories of it and
# the image's baked paths are replaced with symlinks.
# ---------------------------------------------------------------------------
if [ "$(id -u)" = "0" ]; then
	mkdir -p "$CONFIG_DIR" "$DATA_DIR/uploads"

	# Seed the volume with whatever the image ships under public/uploads the
	# first time only; after that the volume is authoritative.
	if [ -d "$APP_DIR/public/uploads" ] && [ ! -L "$APP_DIR/public/uploads" ] && [ -z "$(ls -A "$DATA_DIR/uploads")" ]; then
		cp -a "$APP_DIR/public/uploads/." "$DATA_DIR/uploads/" 2>/dev/null || true
		log "seeded uploads from image: $(ls -A "$DATA_DIR/uploads" | tr '\n' ' ')"
	fi
	mkdir -p "$DATA_DIR/uploads/files" "$DATA_DIR/uploads/profile" \
		"$DATA_DIR/uploads/category" "$DATA_DIR/uploads/system"

	rm -rf "$APP_DIR/public/uploads"
	ln -sfn "$DATA_DIR/uploads" "$APP_DIR/public/uploads"

	# build/ deliberately stays in the container. NodeBB links each plugin's
	# static directory into build/public/plugins/ with a *relative* symlink, so
	# moving build/ onto the volume makes every one of those links resolve
	# against /data instead of /usr/src/app: the compiled bundles still load and
	# only plugin assets 404 — theme fonts, the markdown stylesheet, the emoji
	# table — which reads as a broken CDN rather than a misplaced directory.
	# It is derived state anyway, so it is rebuilt on each boot instead.
	mkdir -p "$APP_DIR/build"

	chown -R "$NODEBB_UID:$NODEBB_GID" "$DATA_DIR" "$APP_DIR/build"
	chown -h "$NODEBB_UID:$NODEBB_GID" "$APP_DIR/public/uploads"
	chown -R "$NODEBB_UID:$NODEBB_GID" "$APP_DIR/logs" 2>/dev/null || true

	# setpriv keeps the environment, so HOME has to be stated explicitly or npm
	# writes its cache to /root and fails.
	export HOME="$APP_DIR"
	log "volume ready at $DATA_DIR, dropping to uid $NODEBB_UID"
	exec setpriv --reuid="$NODEBB_UID" --regid="$NODEBB_GID" --init-groups "$0" "$@"
fi

# ---------------------------------------------------------------------------
# Phase 2 — nodebb user.
# ---------------------------------------------------------------------------
export HOME="${HOME:-$APP_DIR}"
cd "$APP_DIR"

export CONFIG="$CONFIG_DIR/config.json"

# Node sizes its old-space from host RAM, and Railway hosts report far more than
# the container's quota, so webpack happily grows past the cgroup limit and the
# container is OOM-killed with no log line. Derive the cap from the cgroup.
if [ -z "${NODE_OPTIONS:-}" ]; then
	mem_max=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo max)
	case "$mem_max" in
		''|max|*[!0-9]*) mem_max=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) * 1024 )) ;;
	esac
	export NODE_OPTIONS="--max-old-space-size=$(( mem_max / 1024 / 1024 / 2 ))"
	log "NODE_OPTIONS=$NODE_OPTIONS"
fi

# ---------------------------------------------------------------------------
# Railway variables -> nconf keys.
#
# NodeBB loads its whole configuration through nconf, which reads argv, then the
# environment (`__` is the nesting separator), then config.json. Exporting the
# lowercase keys here means every Railway variable stays conventionally named
# and a value changed later — a custom domain, a rotated password — takes effect
# on the next deploy instead of being frozen into config.json at install time.
# ---------------------------------------------------------------------------

# The public URL is the cookie scope, the CSRF origin and the base of every
# absolute link NodeBB emits, so it must match the domain exactly. Railway
# injects RAILWAY_PUBLIC_DOMAIN into the container, which makes the common case
# need no variable at all.
if [ -z "${NODEBB_URL:-}" ]; then
	if [ -z "${RAILWAY_PUBLIC_DOMAIN:-}" ]; then
		log "FATAL: neither NODEBB_URL nor RAILWAY_PUBLIC_DOMAIN is set — generate a public domain for this service first"
		exit 1
	fi
	NODEBB_URL="https://${RAILWAY_PUBLIC_DOMAIN}"
fi
export url="${NODEBB_URL%/}"

# The session signing key. Everything already signed with it becomes invalid if
# it changes, so it is generated once and kept on the volume when the operator
# has not supplied one.
if [ -z "${NODEBB_SECRET:-}" ]; then
	if [ ! -s "$CONFIG_DIR/secret" ]; then
		( umask 077 && node -e 'process.stdout.write(require("crypto").randomBytes(32).toString("hex"))' > "$CONFIG_DIR/secret" )
		log "generated a session secret and stored it on the volume"
	fi
	NODEBB_SECRET=$(cat "$CONFIG_DIR/secret")
fi
export secret="$NODEBB_SECRET"

export database="${NODEBB_DATABASE:-mongo}"

# Railway's MONGO_URL carries no database path, and appending one without
# authSource would make the driver authenticate against `nodebb` while the user
# lives in `admin` — a bare "Authentication failed." on every boot.
if [ "$database" = "mongo" ]; then
	if [ -n "${NODEBB_MONGO_URL:-}" ]; then
		export mongo__uri="$NODEBB_MONGO_URL"
	elif [ -n "${MONGO_URL:-}" ]; then
		export mongo__uri="${MONGO_URL%/}/${NODEBB_DB_NAME:-nodebb}?authSource=${NODEBB_MONGO_AUTH_SOURCE:-admin}"
	else
		log "FATAL: MONGO_URL is not set — reference the MongoDB service, e.g. MONGO_URL=\${{MongoDB.MONGO_URL}}"
		exit 1
	fi
	export mongo__database="${NODEBB_DB_NAME:-nodebb}"
fi

# Redis, when present, becomes the session store instead of the primary
# database — the split NodeBB Inc. runs itself — and is what a future
# multi-process deployment would use for pub/sub.
redis_host="${NODEBB_REDIS_HOST:-${REDISHOST:-}}"
if [ -n "$redis_host" ]; then
	export redis__host="$redis_host"
	export redis__port="${NODEBB_REDIS_PORT:-${REDISPORT:-6379}}"
	export redis__password="${NODEBB_REDIS_PASSWORD:-${REDISPASSWORD:-}}"
	export redis__database="${NODEBB_REDIS_DATABASE:-0}"
	log "session store: redis at $redis__host:$redis__port"
else
	log "session store: $database (no Redis configured)"
fi

# Express hands this straight to proxy-addr. Railway's edge overwrites any
# client-supplied X-Forwarded-For, so trusting every hop resolves to the
# leftmost entry, which is the real client. `true` and `0.0.0.0/0` both throw in
# proxy-addr and kill the process at startup, hence the four half-space CIDRs.
export trust_proxy="${NODEBB_TRUST_PROXY:-0.0.0.0/1,128.0.0.0/1,::/1,8000::/1}"

# ---------------------------------------------------------------------------
# Dependencies. package.json and its lockfile live on the volume so that plugins
# installed from the admin panel (`npm install <plugin> --save`) survive a
# container recreate; the image's node_modules already satisfies the untouched
# file, so an install only runs once something has actually changed.
# ---------------------------------------------------------------------------
[ -f "$CONFIG_DIR/package.json" ] || cp install/package.json "$CONFIG_DIR/package.json"
if [ ! -f "$CONFIG_DIR/package-lock.json" ] && [ -f package-lock.json ]; then
	cp package-lock.json "$CONFIG_DIR/package-lock.json"
fi
ln -sfn "$CONFIG_DIR/package.json" package.json
if [ -f "$CONFIG_DIR/package-lock.json" ]; then
	ln -sfn "$CONFIG_DIR/package-lock.json" package-lock.json
fi

needs_install=0
cmp -s "$CONFIG_DIR/package.json" install/package.json || needs_install=1
[ -d node_modules ] || needs_install=1

if [ -n "${NODEBB_ADDITIONAL_PLUGINS:-}" ]; then
	for plugin in $NODEBB_ADDITIONAL_PLUGINS; do
		if ! grep -q "\"${plugin%@*}\"" "$CONFIG_DIR/package.json"; then
			log "installing plugin $plugin"
			npm install "$plugin" --no-audit --no-fund
			needs_install=1
		fi
	done
fi

if [ "$needs_install" = "1" ]; then
	log "installing dependencies (package.json differs from the image baseline)"
	npm install --omit=dev --no-audit --no-fund
fi

# ---------------------------------------------------------------------------
# First boot: create config.json, the schema, the admin account and the default
# categories in one non-interactive pass. Nothing orders services on Railway, so
# the database may still be starting.
# ---------------------------------------------------------------------------
if [ ! -f "$CONFIG" ]; then
	export NODEBB_ADMIN_USERNAME="${NODEBB_ADMIN_USERNAME:-admin}"
	export NODEBB_ADMIN_EMAIL="${NODEBB_ADMIN_EMAIL:-admin@${RAILWAY_PUBLIC_DOMAIN:-example.dev}}"
	if [ -z "${NODEBB_ADMIN_PASSWORD:-}" ]; then
		log "FATAL: NODEBB_ADMIN_PASSWORD is not set — it is the password for the first administrator"
		exit 1
	fi

	setup_json=$(node -e '
		const e = process.env;
		process.stdout.write(JSON.stringify({
			url: e.url,
			secret: e.secret,
			database: e.database,
			port: e.PORT || "4567",
			submitPluginUsage: e.NODEBB_SUBMIT_PLUGIN_USAGE || "no",
			trust_proxy: e.trust_proxy,
			"admin:username": e.NODEBB_ADMIN_USERNAME,
			"admin:email": e.NODEBB_ADMIN_EMAIL,
			"admin:password": e.NODEBB_ADMIN_PASSWORD,
			"admin:password:confirm": e.NODEBB_ADMIN_PASSWORD,
			"mongo:uri": e.mongo__uri || "",
			"mongo:database": e.mongo__database || "nodebb",
			"redis:host": e.redis__host || "",
			"redis:port": e.redis__port || "",
			"redis:password": e.redis__password || "",
			"redis:database": e.redis__database || "0",
		}));
	')

	log "no config found — running NodeBB setup against $database"
	for attempt in $(seq 1 20); do
		if ./nodebb setup --config="$CONFIG" "$setup_json"; then
			break
		fi
		log "setup attempt $attempt failed (database may still be starting), retrying in 10s"
		sleep 10
	done

	if [ ! -f "$CONFIG" ]; then
		log "FATAL: setup did not produce $CONFIG"
		exit 1
	fi
	md5sum install/package.json | cut -d' ' -f1 > "$CONFIG_DIR/install_hash.md5"
	did_setup=1
	log "setup complete"
fi

# ---------------------------------------------------------------------------
# Upgrades and assets. A moved image tag changes install/package.json, which is
# the signal to run NodeBB's own upgrade — schema migrations plus a rebuild.
# Otherwise the assets are compiled fresh, because build/ is not persisted and
# because the active plugin and theme set lives in the database, not the image.
# ---------------------------------------------------------------------------
pkg_hash=$(md5sum install/package.json | cut -d' ' -f1)
if [ "$pkg_hash" != "$(cat "$CONFIG_DIR/install_hash.md5" 2>/dev/null || true)" ]; then
	log "NodeBB version changed — running upgrade"
	for attempt in $(seq 1 20); do
		if ./nodebb upgrade --config="$CONFIG"; then
			printf '%s' "$pkg_hash" > "$CONFIG_DIR/install_hash.md5"
			break
		fi
		log "upgrade attempt $attempt failed, retrying in 10s"
		sleep 10
	done
elif [ "${did_setup:-0}" != "1" ]; then
	log "building assets"
	for attempt in $(seq 1 20); do
		if ./nodebb build --config="$CONFIG"; then
			break
		fi
		log "build attempt $attempt failed, retrying in 10s"
		sleep 10
	done
fi

log "starting NodeBB on port ${PORT:-4567} at $url"
exec node loader.js --config="$CONFIG" --no-silent --no-daemon
