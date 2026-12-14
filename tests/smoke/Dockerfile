# SPDX-FileCopyrightText: 2026 Euro-Office contributors
# SPDX-License-Identifier: AGPL-3.0-only
#
# Installs a desktop editors .deb on a minimal Ubuntu LTS, as a user would,
# and runs the smoke tests against it. The package comes from the "package"
# build context, a directory with exactly one .deb (see run.sh).

FROM node:22-bookworm-slim AS deps
WORKDIR /smoke
COPY package.json package-lock.json ./
RUN npm ci --omit=dev

FROM ubuntu:24.04
# Mirrors sometimes serve a half-synced index (404 on a package): retry the
# downloads, and below the whole update + install.
RUN echo 'Acquire::Retries "5";' > /etc/apt/apt.conf.d/80-retries

# Only what the tests need; everything the app needs has to come from the
# package's own dependencies.
RUN for i in 1 2 3; do \
        apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
            xvfb xauth x11-apps imagemagick unzip ca-certificates \
        && break; \
        [ "$i" = 3 ] && exit 1; sleep 15; \
    done \
    && rm -rf /var/lib/apt/lists/*

RUN --mount=type=bind,from=package,target=/package \
    for i in 1 2 3; do \
        apt-get update \
        && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends /package/*.deb \
        && break; \
        [ "$i" = 3 ] && exit 1; sleep 15; \
    done \
    && rm -rf /var/lib/apt/lists/*

COPY --from=deps /usr/local/bin/node /usr/local/bin/node
COPY --from=deps /smoke/node_modules /smoke/node_modules
COPY lib /smoke/lib
COPY fixtures /smoke/fixtures
COPY smoke.test.js /smoke/

# As root the app opens a warning dialog before starting, so run as a user
RUN useradd -m tester && mkdir /results && chown tester /results
USER tester
WORKDIR /smoke
ENV RESULTS_DIR=/results
CMD ["node", "--test", "--test-reporter=spec", "--test-concurrency=1", "smoke.test.js"]
