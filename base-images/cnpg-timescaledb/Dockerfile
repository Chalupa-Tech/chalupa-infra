# syntax=docker/dockerfile:1.7
# The market database's image: CloudNativePG's PostgreSQL 16 base plus
# TimescaleDB, for one Debian release named by the build argument DISTRO.
# Built by .github/workflows/build-cnpg-timescaledb.yml; the chart pins it by
# digest (k8s/apps/schwab/timescaledb/values.yaml). Procedure: chalupa-brain
# workstreams/platform/briefs/2026-12-database-upgrades.md.
#
# Every input is pinned: each base by digest, each package by its SHA-256 from
# Timescale's apt index (packagecloud.io/timescale/timescaledb/debian, dists/<distro>).
#
# Timescale's package for a version ships the library of every older version
# built for that release: from 2.13.0 on bookworm, from 2.21.4 (its first
# build) on trixie. So:
#   bookworm  starts the database still at 2.19.3 and updates it to the target;
#   trixie    serves it once it is at 2.21.4 or later.
# check.sh fails the build unless the image holds what its release must serve.

# `system`: the base type that still carries the Barman Cloud binaries the
# chart's in-tree backups run. TimescaleDB 2.32 needs PostgreSQL 16.16 or later.
ARG DISTRO
ARG BASE_bookworm=ghcr.io/cloudnative-pg/postgresql:16.16-202612140810-system-bookworm@sha256:dd8bfe388482515e05c868a93f6915fedb553fde20c86e736ab2833666c9f3a2
ARG BASE_trixie=ghcr.io/cloudnative-pg/postgresql:16.16-202612140810-system-trixie@sha256:e3ae2f977720d94a36115a9e26ce5cadcc8802b0218a3159b142644860df6f65

FROM ${BASE_bookworm} AS base-bookworm
FROM ${BASE_trixie} AS base-trixie

FROM scratch AS debs-bookworm-arm64
ADD --checksum=sha256:ba7263738c678e13b96fd31243302d33728630f8b9e6cd87f0c34a019850e921 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/bookworm/main/t/timescaledb-2-2.32.3-postgresql-16/timescaledb-2-loader-postgresql-16_2.32.3~debian12-1616_arm64.deb \
    /debs/loader.deb
ADD --checksum=sha256:98a4f66b4b7ff0481f95ea434582af74346bab9223a1bfac39733a51286f12b2 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/bookworm/main/t/timescaledb-2-postgresql-16/timescaledb-2-postgresql-16_2.32.3~debian12-1616_arm64.deb \
    /debs/timescaledb.deb

FROM scratch AS debs-bookworm-amd64
ADD --checksum=sha256:1e09d141482714f254c1041f5e47ca0e3c9563c85a40f22086c4fbaa44ca8c9d \
    https://packagecloud.io/timescale/timescaledb/debian/pool/bookworm/main/t/timescaledb-2-2.32.3-postgresql-16/timescaledb-2-loader-postgresql-16_2.32.3~debian12-1616_amd64.deb \
    /debs/loader.deb
ADD --checksum=sha256:ca7a12422c27f04fd63fdff4fb688d38e2b9790af660957976708f0417515c69 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/bookworm/main/t/timescaledb-2-postgresql-16/timescaledb-2-postgresql-16_2.32.3~debian12-1616_amd64.deb \
    /debs/timescaledb.deb

FROM scratch AS debs-trixie-arm64
ADD --checksum=sha256:0caa331a89244fd17969bf753bbe4b204d46c62418acb41f3480de51d9ae2300 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-2.32.3-postgresql-16/timescaledb-2-loader-postgresql-16_2.32.3~debian13-1616_arm64.deb \
    /debs/loader.deb
ADD --checksum=sha256:e2ea22c44ff64667aeeca3316a9a0bb733781e34ab616285439c6df584829275 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-postgresql-16/timescaledb-2-postgresql-16_2.32.3~debian13-1616_arm64.deb \
    /debs/timescaledb.deb

FROM scratch AS debs-trixie-amd64
ADD --checksum=sha256:deb33ba20dac61152533afda075d8db706635fcc71470096179887074a2c3379 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-2.32.3-postgresql-16/timescaledb-2-loader-postgresql-16_2.32.3~debian13-1616_amd64.deb \
    /debs/loader.deb
ADD --checksum=sha256:ac93660f7048e1fd4f12713235e1df7ea2c640cab60b008efd6a1765d9d34ea1 \
    https://packagecloud.io/timescale/timescaledb/debian/pool/trixie/main/t/timescaledb-2-postgresql-16/timescaledb-2-postgresql-16_2.32.3~debian13-1616_amd64.deb \
    /debs/timescaledb.deb

FROM debs-${DISTRO}-${TARGETARCH} AS debs

FROM base-${DISTRO}
ARG DISTRO
ARG BASE_bookworm
ARG BASE_trixie
# The version the packages install, and the version the live database runs
# until its update (the bookworm image must start it there).
ARG TSDB_VERSION=2.32.3
ARG TSDB_INSTALLED=2.19.3
USER root
# dpkg, not apt: nothing is fetched, and a dependency the base lacks fails the
# build instead of being installed unpinned.
RUN --mount=type=bind,from=debs,source=/debs,target=/debs \
    --mount=type=bind,source=check.sh,target=/check.sh \
    dpkg -i /debs/loader.deb /debs/timescaledb.deb \
    && case "$DISTRO" in \
         bookworm) base="$BASE_bookworm"; from="$TSDB_INSTALLED" ;; \
         trixie) base="$BASE_trixie"; from="$TSDB_VERSION" ;; \
         *) echo "DISTRO must be bookworm or trixie" >&2; exit 1 ;; \
       esac \
    && sh /check.sh "$base" "$DISTRO" "$TSDB_VERSION" "$from"
USER 26
