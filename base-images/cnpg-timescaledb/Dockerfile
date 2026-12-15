# syntax=docker/dockerfile:1.7
# The market database's image: CloudNativePG's PostgreSQL 16 base plus TimescaleDB.
# Built by .github/workflows/build-cnpg-timescaledb.yml; the chart pins it by digest
# (k8s/apps/schwab/timescaledb/values.yaml). Procedure and reasons: chalupa-brain
# workstreams/platform/briefs/2026-12-database-upgrades.md, "Procedure for K1 and K2".
#
# Every input is pinned: the base by digest, each package by its SHA-256 from
# Timescale's apt index (packagecloud.io/timescale/timescaledb/debian, dists/trixie).
# A new TimescaleDB or PostgreSQL minor is a change to this file.
#
# Timescale's package for a version ships the library of every older version
# from 2.13.0, so this image starts a database still at TSDB_INSTALLED and can
# then `ALTER EXTENSION timescaledb UPDATE TO '<TSDB_VERSION>'`. The last stage
# fails the build unless both libraries, the update script and a control file
# naming the target are in the image.

# `system`: the base type that still carries the Barman Cloud binaries the
# chart's in-tree backups run. Trixie: bullseye is no longer built, and
# TimescaleDB 2.32 needs PostgreSQL 16.16 or later.
ARG BASE=ghcr.io/cloudnative-pg/postgresql:16.16-202612140810-system-trixie@sha256:e3ae2f977720d94a36115a9e26ce5cadcc8802b0218a3159b142644860df6f65

FROM scratch AS debs-arm64
ADD --checksum=sha256:0caa331a89244fd17969bf753bbe4b204d46c62418acb41f3480de51d9ae2300 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-2.32.3-postgresql-16/timescaledb-2-loader-postgresql-16_2.32.3~debian13-1616_arm64.deb \
    /debs/loader.deb
ADD --checksum=sha256:e2ea22c44ff64667aeeca3316a9a0bb733781e34ab616285439c6df584829275 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-postgresql-16/timescaledb-2-postgresql-16_2.32.3~debian13-1616_arm64.deb \
    /debs/timescaledb.deb

FROM scratch AS debs-amd64
ADD --checksum=sha256:deb33ba20dac61152533afda075d8db706635fcc71470096179887074a2c3379 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-2.32.3-postgresql-16/timescaledb-2-loader-postgresql-16_2.32.3~debian13-1616_amd64.deb \
    /debs/loader.deb
ADD --checksum=sha256:ac93660f7048e1fd4f12713235e1df7ea2c640cab60b008efd6a1765d9d34ea1 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-postgresql-16/timescaledb-2-postgresql-16_2.32.3~debian13-1616_amd64.deb \
    /debs/timescaledb.deb

FROM debs-${TARGETARCH} AS debs

FROM ${BASE}
# The version the packages above install, and the version the live database
# runs until its update: the build checks the image can serve both.
ARG TSDB_VERSION=2.32.3
ARG TSDB_INSTALLED=2.19.3
USER root
# dpkg, not apt: nothing is fetched, and a dependency the base lacks fails the
# build instead of being installed unpinned.
RUN --mount=type=bind,from=debs,source=/debs,target=/debs \
    dpkg -i /debs/loader.deb /debs/timescaledb.deb \
    && set -eu \
    && lib=/usr/lib/postgresql/16/lib \
    && ext=/usr/share/postgresql/16/extension \
    && for pkg in timescaledb-2-loader-postgresql-16 timescaledb-2-postgresql-16; do \
         got="$(dpkg-query -W -f '${Version}' "$pkg")"; \
         case "$got" in "${TSDB_VERSION}~"*) ;; *) echo "$pkg is $got, not $TSDB_VERSION" >&2; exit 1 ;; esac; \
       done \
    && for f in "$lib/timescaledb-${TSDB_INSTALLED}.so" "$lib/timescaledb-tsl-${TSDB_INSTALLED}.so" \
                "$lib/timescaledb-${TSDB_VERSION}.so" "$lib/timescaledb-tsl-${TSDB_VERSION}.so" \
                "$lib/timescaledb.so" \
                "$ext/timescaledb--${TSDB_INSTALLED}--${TSDB_VERSION}.sql"; do \
         [ -f "$f" ] || { echo "missing $f" >&2; exit 1; }; \
       done \
    && grep -qx "default_version = '${TSDB_VERSION}'" "$ext/timescaledb.control" \
       || { echo "timescaledb.control does not name ${TSDB_VERSION}:" >&2; cat "$ext/timescaledb.control" >&2; exit 1; } \
    && postgres --version
USER 26
