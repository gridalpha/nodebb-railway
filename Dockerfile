# NodeBB on Railway
#
# Thin wrapper over the official image. Everything below exists because Railway
# gives a service exactly one volume, mounts it root-owned, and recreates the
# container on every deploy:
#
#   * the official image runs as uid 1001 and never chowns a mount, so the
#     volume has to be prepared by root before privileges are dropped;
#   * NodeBB persists three separate paths (config, uploads, built assets) that
#     have to be folded onto that single volume;
#   * config.json has to be created non-interactively on first boot, then the
#     forum started in the same container.
#
# `latest` on ghcr.io/nodebb/nodebb tracks the master branch, not the stable
# line, so the default is the current stable minor. It floats across its patch
# releases (4.15.x). Override at build time with the NODEBB_VERSION variable.
ARG NODEBB_VERSION=4.15
FROM ghcr.io/nodebb/nodebb:${NODEBB_VERSION}

USER root

# node:*-slim purges ca-certificates, which leaves every non-Node process in the
# image unable to make an HTTPS call. setpriv comes from util-linux and is what
# drops back to the nodebb user after the volume is prepared.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates util-linux \
    && rm -rf /var/lib/apt/lists/*

ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt \
    NODEBB_DATA_DIR=/data \
    TINI_KILL_PROCESS_GROUP=1

COPY entrypoint.sh /usr/local/bin/railway-entrypoint.sh
RUN chmod +x /usr/local/bin/railway-entrypoint.sh

EXPOSE 4567

# tini -s registers as a child subreaper: Railway's runtime holds PID 1, so
# without -s tini reaps nothing and NodeBB's forked workers accumulate.
ENTRYPOINT ["tini", "-s", "--", "/usr/local/bin/railway-entrypoint.sh"]
